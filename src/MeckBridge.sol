// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "@reactive/base/AbstractCallback.sol";
import {IPayable} from "@reactive/interfaces/IPayable.sol";
import {MeckToken} from "./MeckToken.sol";

/// @title MeckBridge
/// @notice Minimal issuer burn-and-mint rail (stand-in for CCTP / OFT). It exists so MeckLab can show the
///         hard case: money that is already moving between chains when a freeze lands.
/// @dev `deliver()` is called by the issuer's relayer. It never mints for a source sender that is blocked
///      on this chain, for a quarantined transfer, or to a blocked recipient: those are held for the issuer.
///      MeckReactive can additionally `quarantine()` a transfer the instant it learns the sender was frozen,
///      before this chain's own blocklist has caught up.
contract MeckBridge is AbstractCallback {
    MeckToken public immutable token;
    address public immutable issuer;
    address public relayer;
    uint256 public nonce;

    struct HeldTransfer {
        address srcSender;
        address recipient;
        uint256 amount;
        bool open;
    }

    mapping(bytes32 => bool) public delivered;
    mapping(bytes32 => bool) public quarantined;
    mapping(bytes32 => HeldTransfer) public held;

    bytes32 public constant R_QUARANTINE = "QUARANTINE";
    bytes32 public constant R_SRC_BLOCKED = "SRC_BLOCKED";
    bytes32 public constant R_DST_BLOCKED = "DST_BLOCKED";

    event BridgeOut(
        bytes32 indexed id, address indexed sender, address recipient, uint256 amount, uint256 dstChainId, uint64 sentAt
    );
    event BridgeIn(bytes32 indexed id, address indexed srcSender, address recipient, uint256 amount, uint64 deliveredAt);
    event Held(bytes32 indexed id, address indexed srcSender, address recipient, uint256 amount, bytes32 reason);
    event Quarantined(bytes32 indexed id, uint64 at);
    event QuarantineMissed(bytes32 indexed id, uint64 at); // transfer had already been delivered
    event Resolved(bytes32 indexed id, bool released);

    error NotIssuer();
    error NotRelayer();
    error ZeroRecipient();
    error AlreadyDelivered();
    error NotHeld();

    modifier onlyIssuer() {
        if (msg.sender != issuer) revert NotIssuer();
        _;
    }

    constructor(IPayable callbackProxy_, address reactive_, MeckToken token_)
        AbstractCallback(callbackProxy_, reactive_)
    {
        token = token_;
        issuer = msg.sender;
    }

    function setRelayer(address relayer_) external onlyIssuer {
        relayer = relayer_;
    }

    // ------------------------------------------------------------------ source
    /// @notice Burn `amount` from the caller here; the relayer mints it on `dstChainId`.
    /// @dev The burn reverts if the caller is blocked on this chain.
    function bridgeOut(uint256 amount, uint256 dstChainId, address recipient) external returns (bytes32 id) {
        if (recipient == address(0)) revert ZeroRecipient();
        token.bridgeBurn(msg.sender, amount);
        id = keccak256(abi.encode(block.chainid, address(this), nonce++));
        emit BridgeOut(id, msg.sender, recipient, amount, dstChainId, uint64(block.timestamp));
    }

    // ------------------------------------------------------------- destination
    function deliver(bytes32 id, address srcSender, address recipient, uint256 amount) external {
        if (msg.sender != relayer) revert NotRelayer();
        if (delivered[id]) revert AlreadyDelivered();
        delivered[id] = true;

        bytes32 reason;
        if (quarantined[id]) reason = R_QUARANTINE;
        else if (token.isBlocked(srcSender)) reason = R_SRC_BLOCKED;
        else if (token.isBlocked(recipient)) reason = R_DST_BLOCKED;

        if (reason != bytes32(0)) {
            held[id] = HeldTransfer(srcSender, recipient, amount, true);
            emit Held(id, srcSender, recipient, amount, reason);
        } else {
            token.bridgeMint(recipient, amount);
            emit BridgeIn(id, srcSender, recipient, amount, uint64(block.timestamp));
        }
    }

    /// @notice Reactive callback: stop a transfer that is still in flight.
    function quarantine(address rc, bytes32 id) external onlyServiceProvider onlyCallbackSender(rc) {
        if (delivered[id]) {
            emit QuarantineMissed(id, uint64(block.timestamp));
            return;
        }
        quarantined[id] = true;
        emit Quarantined(id, uint64(block.timestamp));
    }

    /// @notice Issuer decision on a held transfer: mint it to the recipient, or reject it.
    function resolve(bytes32 id, bool release) external onlyIssuer {
        HeldTransfer storage h = held[id];
        if (!h.open) revert NotHeld();
        h.open = false;
        if (release) token.bridgeMint(h.recipient, h.amount);
        emit Resolved(id, release);
    }

    function coverDebt() external {
        _coverDebt();
    }
}
