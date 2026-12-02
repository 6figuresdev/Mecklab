// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/base/AbstractReactive.sol";
import {IReactive} from "@reactive/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/interfaces/ISystemContract.sol";

/// @title MeckReactive
/// @notice The compliance brain of MeckLab, deployed once on Reactive (Lasna). It watches the issuer's
///         blocklist and bridge events on every registered chain and does three things in the same
///         reactive transaction as the freeze it observes:
///           1. MIRROR   - propagate the block / unblock to every other chain.
///           2. QUARANTINE - hold transfers that are still in flight (burned at the source, not yet minted).
///           3. TAINT    - follow money that already landed: block the recipient on the destination chain.
/// @dev All decisions live here. The destination contracts only apply what the (authenticated) callback says.
contract MeckReactive is AbstractReactive {
    // ------------------------------------------------------------------ config
    uint64 public constant CALLBACK_GAS = 500_000;
    uint256 public constant LOOKBACK = 300; // seconds: how far before a freeze we still treat a transfer as related
    uint256 internal constant RING = 4; // recent outbound transfers remembered per sender
    bytes32 public constant R_TAINT = "TAINT";

    // ------------------------------------------------------------------ topics
    uint256 internal constant T_BLOCKED = uint256(keccak256("Blocked(address,uint64,bytes32)"));
    uint256 internal constant T_UNBLOCKED = uint256(keccak256("Unblocked(address,uint64)"));
    uint256 internal constant T_BRIDGE_OUT =
        uint256(keccak256("BridgeOut(bytes32,address,address,uint256,uint256,uint64)"));
    uint256 internal constant T_BRIDGE_IN = uint256(keccak256("BridgeIn(bytes32,address,address,uint256,uint64)"));
    uint256 internal constant T_HELD = uint256(keccak256("Held(bytes32,address,address,uint256,bytes32)"));

    // ------------------------------------------------------------------- state
    enum TStatus {
        None,
        Seen, // burned at the source, not yet delivered
        Quarantined, // callback sent to hold it at the destination
        Delivered, // minted at the destination
        Tainted, // delivered, recipient blocked
        Held // destination bridge is holding it
    }

    struct Chain {
        address token;
        address bridge;
        bool set;
    }

    struct Flag {
        bool blocked;
        uint64 stamp;
    }

    struct Transfer {
        uint256 srcChain;
        uint256 dstChain;
        address sender;
        address recipient;
        uint64 sentAt;
        TStatus status;
    }

    address public immutable owner;
    mapping(uint256 => Chain) public chains;
    uint256[] public chainIds;

    mapping(address => Flag) public flags;
    mapping(bytes32 => Transfer) public transfers;
    mapping(address => bytes32[RING]) internal ring;
    mapping(address => uint8) internal head;
    mapping(bytes32 => bool) public seen; // replay guard per origin log

    // ------------------------------------------------------------------ events
    event Registered(uint256 indexed chainId, address token, address bridge);
    event FreezeRelayed(address indexed account, uint256 indexed originChain, uint64 stamp);
    event UnfreezeRelayed(address indexed account, uint256 indexed originChain, uint64 stamp);
    event InFlightQuarantined(bytes32 indexed id, address indexed sender, uint256 dstChain);
    event RecipientTainted(bytes32 indexed id, address indexed recipient, uint256 dstChain);

    error NotOwner();

    constructor() {
        owner = msg.sender;
    }

    // ------------------------------------------------------------ registration
    /// @notice Register a chain's token + bridge and subscribe to their events.
    function register(uint256 chainId, address token, address bridge) external {
        if (msg.sender != owner) revert NotOwner();
        if (!chains[chainId].set) chainIds.push(chainId);
        chains[chainId] = Chain(token, bridge, true);

        SYSTEM.subscribe(chainId, token, T_BLOCKED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, token, T_UNBLOCKED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, bridge, T_BRIDGE_OUT, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, bridge, T_BRIDGE_IN, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, bridge, T_HELD, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Registered(chainId, token, bridge);
    }

    function chainCount() external view returns (uint256) {
        return chainIds.length;
    }

    /// @notice Pay outstanding debt to the system contract; a contract in debt stops receiving events.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------- react
    function react(LogRecord calldata log_) external override onlySystem {
        Chain storage c = chains[log_.chainId];
        if (!c.set) return;

        bytes32 key = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
        if (seen[key]) return;
        seen[key] = true;

        if (log_.contractAddress == c.token) {
            if (log_.topic0 == T_BLOCKED) _onBlocked(log_);
            else if (log_.topic0 == T_UNBLOCKED) _onUnblocked(log_);
        } else if (log_.contractAddress == c.bridge) {
            if (log_.topic0 == T_BRIDGE_OUT) _onBridgeOut(log_);
            else if (log_.topic0 == T_BRIDGE_IN) _onBridgeIn(log_);
            else if (log_.topic0 == T_HELD) _onHeld(log_);
        }
    }

    // ------------------------------------------------------------ token events
    function _onBlocked(LogRecord calldata log_) internal {
        address account = address(uint160(log_.topic1));
        (uint64 stamp, bytes32 reason) = abi.decode(log_.data, (uint64, bytes32));

        Flag storage f = flags[account];
        if (stamp < f.stamp || (stamp == f.stamp && f.blocked)) return; // stale or duplicate
        f.blocked = true;
        f.stamp = stamp;

        _mirrorToOthers(log_.chainId, account, true, stamp, reason); // 1. mirror
        _sweep(account, stamp); // 2. quarantine + 3. taint
        emit FreezeRelayed(account, log_.chainId, stamp);
    }

    function _onUnblocked(LogRecord calldata log_) internal {
        address account = address(uint160(log_.topic1));
        uint64 stamp = abi.decode(log_.data, (uint64));

        Flag storage f = flags[account];
        if (stamp <= f.stamp) return; // on a tie, BLOCK wins
        f.blocked = false;
        f.stamp = stamp;

        _mirrorToOthers(log_.chainId, account, false, stamp, bytes32(0));
        emit UnfreezeRelayed(account, log_.chainId, stamp);
    }

    // ----------------------------------------------------------- bridge events
    function _onBridgeOut(LogRecord calldata log_) internal {
        bytes32 id = bytes32(log_.topic1);
        address sender = address(uint160(log_.topic2));
        (address recipient,, uint256 dstChain, uint64 sentAt) =
            abi.decode(log_.data, (address, uint256, uint256, uint64));

        if (!chains[dstChain].set) return;
        Transfer storage t = transfers[id];
        if (t.status != TStatus.None) return;
        t.srcChain = log_.chainId;
        t.dstChain = dstChain;
        t.sender = sender;
        t.recipient = recipient;
        t.sentAt = sentAt;

        if (flags[sender].blocked) {
            // The sender was frozen elsewhere and this chain's blocklist had not caught up yet.
            _quarantine(id, t);
        } else {
            t.status = TStatus.Seen;
            uint8 h = head[sender];
            ring[sender][h % RING] = id;
            head[sender] = h + 1;
        }
    }

    function _onBridgeIn(LogRecord calldata log_) internal {
        bytes32 id = bytes32(log_.topic1);
        address srcSender = address(uint160(log_.topic2));
        (address recipient,, uint64 deliveredAt) = abi.decode(log_.data, (address, uint256, uint64));

        Transfer storage t = transfers[id];
        if (t.status == TStatus.None) {
            // We never saw the BridgeOut (e.g. it predates the subscription): record what we know.
            t.dstChain = log_.chainId;
            t.sender = srcSender;
            t.recipient = recipient;
            t.sentAt = deliveredAt;
        }
        t.status = TStatus.Delivered;

        Flag storage f = flags[srcSender];
        if (f.blocked && uint256(t.sentAt) + LOOKBACK >= f.stamp) {
            _taint(id, t, f.stamp);
        }
    }

    function _onHeld(LogRecord calldata log_) internal {
        bytes32 id = bytes32(log_.topic1);
        Transfer storage t = transfers[id];
        if (t.status == TStatus.None || t.status == TStatus.Seen || t.status == TStatus.Quarantined) {
            t.status = TStatus.Held;
        }
    }

    // ----------------------------------------------------- in-flight handling
    /// @dev Called when an account is frozen: every recent transfer it started is either still in flight
    ///      (quarantine it) or already landed (taint the recipient).
    function _sweep(address account, uint64 stamp) internal {
        bytes32[RING] storage r = ring[account];
        for (uint256 i; i < RING; ++i) {
            bytes32 id = r[i];
            if (id == bytes32(0)) continue;
            Transfer storage t = transfers[id];
            if (uint256(t.sentAt) + LOOKBACK < stamp) continue;
            if (t.status == TStatus.Seen) _quarantine(id, t);
            else if (t.status == TStatus.Delivered) _taint(id, t, stamp);
        }
    }

    function _quarantine(bytes32 id, Transfer storage t) internal {
        t.status = TStatus.Quarantined;
        _callback(t.dstChain, chains[t.dstChain].bridge, abi.encodeWithSignature("quarantine(address,bytes32)", address(0), id));
        emit InFlightQuarantined(id, t.sender, t.dstChain);
    }

    function _taint(bytes32 id, Transfer storage t, uint64 stamp) internal {
        t.status = TStatus.Tainted;
        address recipient = t.recipient;
        // Follow the money: the recipient is flagged so any onward bridge-out is also caught.
        flags[recipient] = Flag(true, stamp);
        _mirrorTo(t.dstChain, recipient, true, stamp, R_TAINT);
        emit RecipientTainted(id, recipient, t.dstChain);
    }

    // --------------------------------------------------------------- callbacks
    function _mirrorToOthers(uint256 originChain, address account, bool blocked_, uint64 stamp, bytes32 reason)
        internal
    {
        uint256 n = chainIds.length;
        for (uint256 i; i < n; ++i) {
            uint256 cid = chainIds[i];
            if (cid != originChain) _mirrorTo(cid, account, blocked_, stamp, reason);
        }
    }

    function _mirrorTo(uint256 chainId, address account, bool blocked_, uint64 stamp, bytes32 reason) internal {
        _callback(
            chainId,
            chains[chainId].token,
            abi.encodeWithSignature("mirror(address,address,bool,uint64,bytes32)", address(0), account, blocked_, stamp, reason)
        );
    }

    /// @dev The first payload argument (address(0)) is overwritten by Reactive with this contract's address.
    function _callback(uint256 chainId, address target, bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId, recipient: target, gasLimit: CALLBACK_GAS, payload: payload
            })
        );
    }
}
