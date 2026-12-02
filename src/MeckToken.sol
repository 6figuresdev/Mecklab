// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "@reactive/base/AbstractCallback.sol";
import {IPayable} from "@reactive/interfaces/IPayable.sol";

/// @title MeckToken
/// @notice Regulated stablecoin with an issuer-controlled, per-address blocklist (USDC-style: a blocked
///         address can neither send nor receive). The same contract is deployed on every chain; the
///         MeckReactive contract on Reactive keeps the blocklists in sync through `mirror()`.
/// @dev Two kinds of events on purpose:
///      - `Blocked` / `Unblocked` are PRIMARY issuer actions. MeckReactive subscribes to them.
///      - `Mirrored` is emitted when a synced state arrives. MeckReactive does NOT subscribe to it,
///        so a mirror can never echo back and loop.
contract MeckToken is AbstractCallback {
    // ---------------------------------------------------------------- ERC-20
    string public constant name = "MeckLab Dollar";
    string public constant symbol = "mUSD";
    uint8 public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ------------------------------------------------------------ compliance
    struct Status {
        bool blocked;
        uint64 stamp; // time (seconds) of the issuer action that produced this state
        bytes32 reason;
    }

    address public immutable issuer;
    address public bridge;
    mapping(address => Status) public status;

    /// @notice Primary issuer actions. `stamp` is the origin chain's block time.
    event Blocked(address indexed account, uint64 stamp, bytes32 reason);
    event Unblocked(address indexed account, uint64 stamp);
    /// @notice A synced state arrived from Reactive. `appliedAt - stamp` is the escape window.
    event Mirrored(address indexed account, bool blocked, uint64 stamp, bytes32 reason, uint64 appliedAt, bool applied);

    error NotIssuer();
    error NotBridge();
    error AccountBlocked(address account);
    error BridgeAlreadySet();
    error InsufficientBalance();
    error InsufficientAllowance();

    modifier onlyIssuer() {
        if (msg.sender != issuer) revert NotIssuer();
        _;
    }

    modifier onlyBridge() {
        if (msg.sender != bridge) revert NotBridge();
        _;
    }

    /// @param callbackProxy_ Reactive callback proxy of this chain.
    /// @param reactive_ MeckReactive address on Reactive (the only authorised callback sender).
    constructor(IPayable callbackProxy_, address reactive_) AbstractCallback(callbackProxy_, reactive_) {
        issuer = msg.sender;
    }

    function setBridge(address bridge_) external onlyIssuer {
        if (bridge != address(0)) revert BridgeAlreadySet();
        bridge = bridge_;
    }

    // ------------------------------------------------- issuer: primary actions
    function blockAccount(address account, bytes32 reason) external onlyIssuer {
        uint64 stamp = uint64(block.timestamp);
        status[account] = Status(true, stamp, reason);
        emit Blocked(account, stamp, reason);
    }

    function unblockAccount(address account) external onlyIssuer {
        uint64 stamp = uint64(block.timestamp);
        status[account] = Status(false, stamp, bytes32(0));
        emit Unblocked(account, stamp);
    }

    function isBlocked(address account) public view returns (bool) {
        return status[account].blocked;
    }

    // --------------------------------------------- Reactive: synced state in
    /// @notice Apply a state synced from another chain.
    /// @dev Last-writer-wins on the origin timestamp; on an exact tie, BLOCK wins (fail safe).
    ///      The first argument is the placeholder Reactive overwrites with the reactive contract's address.
    function mirror(address rc, address account, bool blocked_, uint64 stamp, bytes32 reason)
        external
        onlyServiceProvider
        onlyCallbackSender(rc)
    {
        Status storage s = status[account];
        bool newer = stamp > s.stamp || (stamp == s.stamp && blocked_ && !s.blocked);
        if (newer) {
            s.blocked = blocked_;
            s.stamp = stamp;
            s.reason = blocked_ ? reason : bytes32(0);
        }
        emit Mirrored(account, blocked_, stamp, reason, uint64(block.timestamp), newer);
    }

    /// @notice Pay any callback debt owed to the callback proxy out of this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------- bridge entry points
    function mint(address to, uint256 amount) external onlyIssuer {
        _update(address(0), to, amount);
    }

    function bridgeMint(address to, uint256 amount) external onlyBridge {
        _update(address(0), to, amount);
    }

    function bridgeBurn(address from, uint256 amount) external onlyBridge {
        _update(from, address(0), amount);
    }

    // ------------------------------------------------------------- ERC-20 core
    function transfer(address to, uint256 amount) external returns (bool) {
        _update(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (isBlocked(msg.sender)) revert AccountBlocked(msg.sender);
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - amount;
        }
        _update(from, to, amount);
        return true;
    }

    function _update(address from, address to, uint256 amount) internal {
        if (from != address(0)) {
            if (status[from].blocked) revert AccountBlocked(from);
            if (balanceOf[from] < amount) revert InsufficientBalance();
            unchecked {
                balanceOf[from] -= amount;
            }
        } else {
            totalSupply += amount;
        }
        if (to != address(0)) {
            if (status[to].blocked) revert AccountBlocked(to);
            balanceOf[to] += amount;
        } else {
            totalSupply -= amount;
        }
        emit Transfer(from, to, amount);
    }
}
