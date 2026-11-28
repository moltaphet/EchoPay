// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @title EchoPay v2
 * @notice Escrowed on-chain invoices settled in native USDC on Arc Network.
 * @dev Arc uses USDC as the native gas token, so payments use `msg.value` (18 decimals).
 *
 * Lifecycle:
 *   Open ──(paid in full)──► Funded ──(payer approves, or review period ends)──► Released
 *    │                          │
 *    │                          └──(creator refunds)──► Refunded
 *    ├──(creator refunds, or deadline passes unpaid)──► Refunded
 *    └──(payer disputes; needs an arbiter)──► Disputed ──(arbiter splits)──► Resolved
 *                                                │
 *                                                ├──(disputer withdraws)──► back to Open / Funded
 *                                                └──(arbiter silent 30 days)──► Refunded
 *
 * Money never leaves the contract on payment. Recipients withdraw their credited balance
 * (pull pattern) and payers claim refunds pro-rata to what they paid, so a recipient that
 * rejects transfers can never block an invoice.
 */
contract EchoPay {
    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    enum Status {
        Open, // accepting payments
        Funded, // paid in full, inside the review period
        Disputed, // frozen until the arbiter rules or the dispute is withdrawn
        Released, // escrow credited to recipients
        Refunded, // escrow returned to payers
        Resolved // arbiter split the escrow between payers and recipients
    }

    struct RecipientShare {
        address account;
        /// @dev Share in basis points; all shares sum to 10_000.
        uint16 bps;
    }

    struct Invoice {
        uint256 id;
        address creator;
        /// @dev Neutral party that rules on disputes; address(0) disables disputes.
        address arbiter;
        uint256 amount;
        /// @dev Cumulative amount paid in.
        uint256 amountPaid;
        string description;
        /// @dev Unix deadline for full payment; 0 = none. Extended by time spent disputed.
        uint256 deadline;
        /// @dev Seconds payers have to dispute after full payment before anyone may release.
        uint256 reviewPeriod;
        Status status;
        bool recurring;
        bool recurringCancelled;
        uint32 intervalDays;
        uint256 parentId;
        uint256 nextRenewalAt;
        uint256 createdAt;
        /// @dev When the invoice became fully paid; shifted forward by time spent disputed.
        uint256 fundedAt;
        uint256 closedAt;
    }

    struct CreatorStats {
        uint256 invoiceCount;
        uint256 totalInvoiced;
        uint256 totalReleased;
        uint256 totalRefunded;
        uint256 inEscrow;
        uint256 openCount;
        uint256 fundedCount;
        uint256 disputedCount;
        uint256 releasedCount;
        uint256 refundedCount;
        uint256 expiredCount;
    }

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    error InvalidAmount();
    error InvalidDescription();
    error InvalidDeadline();
    error InvalidSplits();
    error InvalidInterval();
    error InvalidArbiter();
    error InvalidReviewPeriod();
    error InvalidBps();
    error InvoiceNotFound();
    error WrongStatus();
    error InvoiceExpired();
    error PaymentTooSmall();
    error PaymentTooLarge();
    error NotCreator();
    error NotArbiter();
    error NotAuthorized();
    error NoArbiter();
    error ReviewPeriodOver();
    error ReviewPeriodActive();
    error DisputeNotStale();
    error NotRecurring();
    error RecurringCancelled();
    error RenewalNotReady();
    error AlreadyRenewed();
    error InvalidDisputeReason();
    error NothingToClaim();
    error TransferFailed();

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event InvoiceCreated(
        uint256 indexed id,
        address indexed creator,
        address indexed arbiter,
        uint256 amount,
        string description,
        uint256 deadline,
        uint256 reviewPeriod,
        bool recurring,
        uint32 intervalDays,
        uint256 parentId
    );
    event PaymentReceived(
        uint256 indexed id,
        address indexed payer,
        uint256 amount,
        uint256 amountPaid,
        uint256 remaining
    );
    event InvoiceFunded(uint256 indexed id, uint256 reviewEndsAt);
    event InvoiceReleased(uint256 indexed id, address indexed by, uint256 amount);
    event InvoiceRefunded(uint256 indexed id, address indexed by, uint256 amount);
    event DisputeRaised(uint256 indexed id, address indexed raisedBy, string reason);
    event DisputeWithdrawn(uint256 indexed id, address indexed by);
    event DisputeResolved(
        uint256 indexed id, address indexed arbiter, uint256 refunded, uint256 released
    );
    event RefundClaimed(uint256 indexed id, address indexed payer, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);
    event InvoiceRenewed(uint256 indexed parentId, uint256 indexed newId, address indexed creator);
    event RecurringStopped(uint256 indexed id, address indexed creator);

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    uint256 public constant MAX_DESCRIPTION_LENGTH = 280;
    uint256 public constant MAX_DISPUTE_REASON_LENGTH = 200;
    uint256 public constant MAX_SPLITS = 8;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint32 public constant MIN_INTERVAL_DAYS = 1;
    uint32 public constant MAX_INTERVAL_DAYS = 365;
    uint256 public constant MAX_REVIEW_PERIOD = 90 days;
    /// @notice A payer must have paid at least this share of the invoice to raise a dispute.
    uint256 public constant MIN_DISPUTE_SHARE_BPS = 1000; // 10%
    /// @notice After this long without a ruling, anyone may refund a disputed invoice.
    uint256 public constant ARBITER_TIMEOUT = 30 days;

    uint256 private _nextId = 1;

    mapping(uint256 => Invoice) private _invoices;
    mapping(uint256 => RecipientShare[]) private _splits;
    mapping(address => uint256[]) private _creatorInvoices;

    /// @dev invoiceId => payer => cumulative amount paid.
    mapping(uint256 => mapping(address => uint256)) private _paidBy;
    /// @dev invoiceId => payer => refund already claimed.
    mapping(uint256 => mapping(address => bool)) private _refundClaimed;
    /// @dev invoiceId => total amount set aside for payer refunds.
    mapping(uint256 => uint256) private _refundPool;
    /// @dev invoiceId => amount still held in escrow (not yet released or refunded).
    mapping(uint256 => uint256) private _escrowed;

    mapping(uint256 => string) private _disputeReasons;
    mapping(uint256 => address) private _disputeRaiser;
    mapping(uint256 => uint256) private _disputedAt;
    mapping(uint256 => Status) private _statusBeforeDispute;

    /// @notice Native USDC credited to an account and ready to withdraw.
    mapping(address => uint256) public pendingWithdrawal;
    /// @notice parentId => id of the invoice created when it was renewed (0 if not renewed).
    mapping(uint256 => uint256) public renewedTo;

    /*//////////////////////////////////////////////////////////////
                              CREATE & PAY
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Create an escrowed invoice.
     * @param description Memo (1–280 bytes).
     * @param amount Total amount due in wei.
     * @param deadline Unix deadline for full payment; 0 for none.
     * @param splits Recipients and bps (1–8 unique entries summing to 10_000).
     * @param arbiter Dispute arbiter; address(0) disables disputes. Must not be the creator
     *        or a recipient.
     * @param reviewPeriod Seconds after full payment during which payers may dispute (≤ 90 days).
     *        0 lets anyone release as soon as the invoice is fully paid.
     * @param recurring Whether this starts a recurring series.
     * @param intervalDays Renewal interval in days (1–365 if recurring, else 0).
     */
    function createInvoice(
        string calldata description,
        uint256 amount,
        uint256 deadline,
        RecipientShare[] calldata splits,
        address arbiter,
        uint256 reviewPeriod,
        bool recurring,
        uint32 intervalDays
    ) external returns (uint256 id) {
        uint256 descLen = bytes(description).length;
        if (descLen == 0 || descLen > MAX_DESCRIPTION_LENGTH) revert InvalidDescription();
        if (amount == 0) revert InvalidAmount();
        if (deadline != 0 && deadline <= block.timestamp) revert InvalidDeadline();
        if (reviewPeriod > MAX_REVIEW_PERIOD) revert InvalidReviewPeriod();
        _validateSplits(splits, arbiter);
        if (arbiter == msg.sender) revert InvalidArbiter();

        if (recurring) {
            if (intervalDays < MIN_INTERVAL_DAYS || intervalDays > MAX_INTERVAL_DAYS) {
                revert InvalidInterval();
            }
        } else if (intervalDays != 0) {
            revert InvalidInterval();
        }

        id = _mintInvoice(
            msg.sender,
            arbiter,
            description,
            amount,
            deadline,
            reviewPeriod,
            splits,
            recurring,
            intervalDays,
            0
        );
    }

    /**
     * @notice Pay any amount up to the remaining balance. Funds are held in escrow.
     * @param id Invoice id.
     */
    function payInvoice(uint256 id) external payable {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Open) revert WrongStatus();
        if (_isExpired(inv)) revert InvoiceExpired();
        if (msg.value == 0) revert PaymentTooSmall();

        uint256 remaining = inv.amount - inv.amountPaid;
        if (msg.value > remaining) revert PaymentTooLarge();

        inv.amountPaid += msg.value;
        _paidBy[id][msg.sender] += msg.value;
        _escrowed[id] += msg.value;

        emit PaymentReceived(id, msg.sender, msg.value, inv.amountPaid, remaining - msg.value);

        if (inv.amountPaid == inv.amount) {
            inv.status = Status.Funded;
            inv.fundedAt = block.timestamp;
            emit InvoiceFunded(id, block.timestamp + inv.reviewPeriod);
        }
    }

    /*//////////////////////////////////////////////////////////////
                          RELEASE & REFUND
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Release escrow to the recipients.
     * @dev A payer who funded more than half of the invoice may release early (accepting the
     *      work); anyone may release once the review period has ended without a dispute.
     *      The majority rule stops a dust co-payer from cutting other payers' review short.
     */
    function release(uint256 id) external {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Funded) revert WrongStatus();
        if (block.timestamp < _reviewEndsAt(inv) && !_isMajorityPayer(id, inv.amount, msg.sender)) {
            revert ReviewPeriodActive();
        }

        uint256 amount = _escrowed[id];
        inv.status = Status.Released;
        inv.closedAt = block.timestamp;
        _creditRecipients(id, amount);
        _scheduleRenewal(inv);

        emit InvoiceReleased(id, msg.sender, amount);
    }

    /**
     * @notice Refund everything held in escrow to the payers.
     * @dev The creator may refund at any time before release (including to concede a dispute).
     *      Anyone may refund an invoice whose deadline passed before it was fully paid.
     */
    function refund(uint256 id) external {
        Invoice storage inv = _get(id);
        Status s = inv.status;
        if (msg.sender == inv.creator) {
            if (s != Status.Open && s != Status.Funded && s != Status.Disputed) {
                revert WrongStatus();
            }
        } else if (!(s == Status.Open && _isExpired(inv))) {
            revert NotAuthorized();
        }

        if (s == Status.Disputed) _clearDispute(id);
        _refundAll(inv);
    }

    /**
     * @notice Claim your pro-rata share of a refunded or resolved invoice.
     */
    function claimRefund(uint256 id) external {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Refunded && inv.status != Status.Resolved) revert WrongStatus();

        uint256 share = _refundShare(id, inv.amountPaid, msg.sender);
        if (share == 0) revert NothingToClaim();

        _refundClaimed[id][msg.sender] = true;
        emit RefundClaimed(id, msg.sender, share);

        (bool ok,) = msg.sender.call{ value: share }("");
        if (!ok) revert TransferFailed();
    }

    /**
     * @notice Withdraw native USDC credited to you from released or resolved invoices.
     */
    function withdraw() external {
        uint256 amount = pendingWithdrawal[msg.sender];
        if (amount == 0) revert NothingToClaim();

        pendingWithdrawal[msg.sender] = 0;
        emit Withdrawal(msg.sender, amount);

        (bool ok,) = msg.sender.call{ value: amount }("");
        if (!ok) revert TransferFailed();
    }

    /*//////////////////////////////////////////////////////////////
                                DISPUTES
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Freeze the invoice and ask the arbiter to rule.
     * @dev Requires an arbiter. Caller must have paid at least 10% of the invoice. While the
     *      invoice is Funded, disputes are only allowed inside the review period.
     */
    function raiseDispute(uint256 id, string calldata reason) external {
        Invoice storage inv = _get(id);
        if (inv.arbiter == address(0)) revert NoArbiter();

        Status s = inv.status;
        if (s == Status.Open) {
            if (_isExpired(inv)) revert InvoiceExpired();
        } else if (s == Status.Funded) {
            if (block.timestamp >= _reviewEndsAt(inv)) revert ReviewPeriodOver();
        } else {
            revert WrongStatus();
        }

        uint256 reasonLen = bytes(reason).length;
        if (reasonLen == 0 || reasonLen > MAX_DISPUTE_REASON_LENGTH) {
            revert InvalidDisputeReason();
        }
        if (!_hasDisputeStake(id, inv.amount, msg.sender)) revert NotAuthorized();

        _statusBeforeDispute[id] = s;
        _disputeRaiser[id] = msg.sender;
        _disputedAt[id] = block.timestamp;
        _disputeReasons[id] = reason;
        inv.status = Status.Disputed;

        emit DisputeRaised(id, msg.sender, reason);
    }

    /**
     * @notice The payer who raised the dispute drops it. The clock resumes where it stopped.
     */
    function withdrawDispute(uint256 id) external {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Disputed) revert WrongStatus();
        if (msg.sender != _disputeRaiser[id]) revert NotAuthorized();

        // Give back the time spent frozen to whichever clock was running.
        uint256 frozen = block.timestamp - _disputedAt[id];
        Status prev = _statusBeforeDispute[id];
        if (prev == Status.Funded) {
            inv.fundedAt += frozen;
        } else if (inv.deadline != 0) {
            inv.deadline += frozen;
        }
        inv.status = prev;
        _clearDispute(id);

        emit DisputeWithdrawn(id, msg.sender);
    }

    /**
     * @notice Arbiter ruling: `refundBps` of the escrow goes back to payers, the rest is
     *         released to recipients.
     */
    function resolveDispute(uint256 id, uint16 refundBps) external {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Disputed) revert WrongStatus();
        if (msg.sender != inv.arbiter) revert NotArbiter();
        if (refundBps > BPS_DENOMINATOR) revert InvalidBps();

        uint256 escrow = _escrowed[id];
        uint256 refunded = (escrow * refundBps) / BPS_DENOMINATOR;
        uint256 released = escrow - refunded;

        _clearDispute(id);
        _refundPool[id] = refunded;
        inv.status = Status.Resolved;
        inv.closedAt = block.timestamp;
        _creditRecipients(id, released);

        emit DisputeResolved(id, msg.sender, refunded, released);
    }

    /**
     * @notice If the arbiter has not ruled within ARBITER_TIMEOUT, anyone may refund payers.
     */
    function refundStaleDispute(uint256 id) external {
        Invoice storage inv = _get(id);
        if (inv.status != Status.Disputed) revert WrongStatus();
        if (block.timestamp < _disputedAt[id] + ARBITER_TIMEOUT) revert DisputeNotStale();

        _clearDispute(id);
        _refundAll(inv);
    }

    /*//////////////////////////////////////////////////////////////
                               RECURRING
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Create the next invoice in a recurring series once the interval has elapsed.
     * @param parentId A released recurring invoice owned by the caller.
     */
    function renewInvoice(uint256 parentId) external returns (uint256 newId) {
        Invoice storage parent = _get(parentId);
        if (msg.sender != parent.creator) revert NotCreator();
        if (!parent.recurring) revert NotRecurring();
        if (parent.recurringCancelled) revert RecurringCancelled();
        if (parent.status != Status.Released) revert WrongStatus();
        if (renewedTo[parentId] != 0) revert AlreadyRenewed();
        if (block.timestamp < parent.nextRenewalAt) revert RenewalNotReady();

        RecipientShare[] memory splits = _splits[parentId];
        uint256 rootId = parent.parentId == 0 ? parentId : parent.parentId;
        uint256 newDeadline =
            parent.deadline == 0 ? 0 : block.timestamp + (parent.deadline - parent.createdAt);

        newId = _mintInvoice(
            parent.creator,
            parent.arbiter,
            parent.description,
            parent.amount,
            newDeadline,
            parent.reviewPeriod,
            splits,
            true,
            parent.intervalDays,
            rootId
        );
        renewedTo[parentId] = newId;

        emit InvoiceRenewed(parentId, newId, parent.creator);
    }

    /// @notice Stop further renewals of this invoice. Does not affect its payment or escrow.
    function cancelRecurring(uint256 id) external {
        Invoice storage inv = _get(id);
        if (msg.sender != inv.creator) revert NotCreator();
        if (!inv.recurring) revert NotRecurring();
        if (inv.recurringCancelled) revert RecurringCancelled();
        if (renewedTo[id] != 0) revert AlreadyRenewed();

        inv.recurringCancelled = true;
        inv.nextRenewalAt = 0;

        emit RecurringStopped(id, msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function getInvoice(uint256 id) external view returns (Invoice memory) {
        return _get(id);
    }

    function getSplits(uint256 id) external view returns (RecipientShare[] memory) {
        _get(id);
        return _splits[id];
    }

    function getDispute(uint256 id)
        external
        view
        returns (address raisedBy, uint256 raisedAt, uint256 staleAt, string memory reason)
    {
        _get(id);
        raisedBy = _disputeRaiser[id];
        raisedAt = _disputedAt[id];
        staleAt = raisedAt == 0 ? 0 : raisedAt + ARBITER_TIMEOUT;
        reason = _disputeReasons[id];
    }

    /// @notice Amount currently held in escrow for this invoice.
    function escrowed(uint256 id) external view returns (uint256) {
        _get(id);
        return _escrowed[id];
    }

    function paidBy(uint256 id, address payer) external view returns (uint256) {
        return _paidBy[id][payer];
    }

    /// @notice Refund `payer` can claim right now (0 if none or already claimed).
    function claimableRefund(uint256 id, address payer) external view returns (uint256) {
        Invoice storage inv = _invoices[id];
        if (inv.status != Status.Refunded && inv.status != Status.Resolved) return 0;
        return _refundShare(id, inv.amountPaid, payer);
    }

    function remainingAmount(uint256 id) external view returns (uint256) {
        Invoice storage inv = _get(id);
        return inv.amount - inv.amountPaid;
    }

    /// @notice Timestamp after which anyone may release a Funded invoice (0 if not Funded).
    function releasableAt(uint256 id) external view returns (uint256) {
        Invoice storage inv = _get(id);
        return inv.status == Status.Funded ? _reviewEndsAt(inv) : 0;
    }

    function canDispute(uint256 id, address account) external view returns (bool) {
        Invoice storage inv = _invoices[id];
        if (inv.id == 0 || inv.arbiter == address(0)) return false;
        if (inv.status == Status.Open) {
            if (_isExpired(inv)) return false;
        } else if (inv.status == Status.Funded) {
            if (block.timestamp >= _reviewEndsAt(inv)) return false;
        } else {
            return false;
        }
        return _hasDisputeStake(id, inv.amount, account);
    }

    function isPayable(uint256 id) external view returns (bool) {
        Invoice storage inv = _invoices[id];
        return inv.id != 0 && inv.status == Status.Open && !_isExpired(inv);
    }

    function isExpired(uint256 id) external view returns (bool) {
        Invoice storage inv = _invoices[id];
        return inv.id != 0 && inv.status == Status.Open && _isExpired(inv);
    }

    function invoiceExists(uint256 id) external view returns (bool) {
        return _invoices[id].id != 0;
    }

    function totalInvoices() external view returns (uint256) {
        return _nextId - 1;
    }

    function getInvoicesByCreator(address creator) external view returns (uint256[] memory) {
        return _creatorInvoices[creator];
    }

    function getMyInvoices(address creator) external view returns (Invoice[] memory invoices) {
        uint256[] storage ids = _creatorInvoices[creator];
        uint256 len = ids.length;
        invoices = new Invoice[](len);
        for (uint256 i = 0; i < len; ++i) {
            invoices[i] = _invoices[ids[i]];
        }
    }

    function getCreatorStats(address creator) external view returns (CreatorStats memory stats) {
        uint256[] storage ids = _creatorInvoices[creator];
        uint256 len = ids.length;
        stats.invoiceCount = len;

        for (uint256 i = 0; i < len; ++i) {
            uint256 id = ids[i];
            Invoice storage inv = _invoices[id];
            stats.totalInvoiced += inv.amount;
            stats.inEscrow += _escrowed[id];

            Status s = inv.status;
            if (s == Status.Released) {
                ++stats.releasedCount;
                stats.totalReleased += inv.amountPaid;
            } else if (s == Status.Refunded) {
                ++stats.refundedCount;
                stats.totalRefunded += _refundPool[id];
            } else if (s == Status.Resolved) {
                ++stats.releasedCount;
                stats.totalReleased += inv.amountPaid - _refundPool[id];
                stats.totalRefunded += _refundPool[id];
            } else if (s == Status.Disputed) {
                ++stats.disputedCount;
            } else if (s == Status.Funded) {
                ++stats.fundedCount;
            } else if (_isExpired(inv)) {
                ++stats.expiredCount;
            } else {
                ++stats.openCount;
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _get(uint256 id) internal view returns (Invoice storage inv) {
        inv = _invoices[id];
        if (inv.id == 0) revert InvoiceNotFound();
    }

    function _isExpired(Invoice storage inv) internal view returns (bool) {
        return inv.deadline != 0 && block.timestamp > inv.deadline;
    }

    function _reviewEndsAt(Invoice storage inv) internal view returns (uint256) {
        return inv.fundedAt + inv.reviewPeriod;
    }

    function _hasDisputeStake(uint256 id, uint256 amount, address account)
        internal
        view
        returns (bool)
    {
        uint256 paid = _paidBy[id][account];
        return paid != 0 && paid * BPS_DENOMINATOR >= amount * MIN_DISPUTE_SHARE_BPS;
    }

    function _isMajorityPayer(uint256 id, uint256 amount, address account)
        internal
        view
        returns (bool)
    {
        return _paidBy[id][account] * 2 > amount;
    }

    function _refundShare(uint256 id, uint256 amountPaid, address payer)
        internal
        view
        returns (uint256)
    {
        if (_refundClaimed[id][payer] || amountPaid == 0) return 0;
        return (_refundPool[id] * _paidBy[id][payer]) / amountPaid;
    }

    function _refundAll(Invoice storage inv) internal {
        uint256 id = inv.id;
        uint256 amount = _escrowed[id];
        _escrowed[id] = 0;
        _refundPool[id] = amount;
        inv.status = Status.Refunded;
        inv.closedAt = block.timestamp;
        emit InvoiceRefunded(id, msg.sender, amount);
    }

    function _clearDispute(uint256 id) internal {
        delete _disputeRaiser[id];
        delete _disputedAt[id];
        delete _disputeReasons[id];
        delete _statusBeforeDispute[id];
    }

    /// @dev Pro-rata credit with the rounding remainder going to the last recipient.
    function _creditRecipients(uint256 id, uint256 amount) internal {
        _escrowed[id] = 0;
        if (amount == 0) return;

        RecipientShare[] storage splits = _splits[id];
        uint256 len = splits.length;
        uint256 credited = 0;
        for (uint256 i = 0; i < len; ++i) {
            uint256 share = i == len - 1
                ? amount - credited
                : (amount * uint256(splits[i].bps)) / BPS_DENOMINATOR;
            credited += share;
            pendingWithdrawal[splits[i].account] += share;
        }
    }

    function _scheduleRenewal(Invoice storage inv) internal {
        if (inv.recurring && !inv.recurringCancelled) {
            inv.nextRenewalAt = inv.fundedAt + (uint256(inv.intervalDays) * 1 days);
        }
    }

    function _mintInvoice(
        address creator,
        address arbiter,
        string memory description,
        uint256 amount,
        uint256 deadline,
        uint256 reviewPeriod,
        RecipientShare[] memory splits,
        bool recurring,
        uint32 intervalDays,
        uint256 parentId
    ) internal returns (uint256 id) {
        id = _nextId++;

        Invoice storage inv = _invoices[id];
        inv.id = id;
        inv.creator = creator;
        inv.arbiter = arbiter;
        inv.amount = amount;
        inv.description = description;
        inv.deadline = deadline;
        inv.reviewPeriod = reviewPeriod;
        inv.recurring = recurring;
        inv.intervalDays = intervalDays;
        inv.parentId = parentId;
        inv.createdAt = block.timestamp;

        for (uint256 i = 0; i < splits.length; ++i) {
            _splits[id].push(splits[i]);
        }
        _creatorInvoices[creator].push(id);

        emit InvoiceCreated(
            id,
            creator,
            arbiter,
            amount,
            description,
            deadline,
            reviewPeriod,
            recurring,
            intervalDays,
            parentId
        );
    }

    function _validateSplits(RecipientShare[] calldata splits, address arbiter) internal pure {
        uint256 len = splits.length;
        if (len == 0 || len > MAX_SPLITS) revert InvalidSplits();

        uint256 totalBps = 0;
        for (uint256 i = 0; i < len; ++i) {
            address account = splits[i].account;
            if (account == address(0) || splits[i].bps == 0) revert InvalidSplits();
            if (arbiter != address(0) && account == arbiter) revert InvalidArbiter();
            for (uint256 j = 0; j < i; ++j) {
                if (splits[j].account == account) revert InvalidSplits();
            }
            totalBps += splits[i].bps;
        }
        if (totalBps != BPS_DENOMINATOR) revert InvalidSplits();
    }
}
