// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IPayable} from "@reactive/interfaces/IPayable.sol";
import {IReactive} from "@reactive/interfaces/IReactive.sol";
import {MeckToken} from "../src/MeckToken.sol";
import {MeckBridge} from "../src/MeckBridge.sol";
import {MeckReactive} from "../src/MeckReactive.sol";
import {MockSystem, LeanMockSystem} from "./MockSystem.sol";

/// @dev Two chains are simulated inside one EVM. "Base" = chain id 84532, "Unichain" = 1301.
///      Origin events are turned into LogRecords by `_relay()` exactly like Reactive would deliver them,
///      and recorded callbacks are delivered by `_deliver()` through the right chain's callback proxy.
contract MeckLabTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    uint256 internal constant BASE = 84532;
    uint256 internal constant UNI = 1301;

    address payable internal constant PROXY_BASE = payable(address(0xB0B01));
    address payable internal constant PROXY_UNI = payable(address(0xB0B02));

    MockSystem internal sys;
    MeckReactive internal rc;
    MeckToken internal tBase;
    MeckToken internal tUni;
    MeckBridge internal brBase;
    MeckBridge internal brUni;

    address internal relayer = address(0xFEED);
    address internal attacker = address(0xA77AC);
    address internal accomplice = address(0xACC0);
    address internal alice = address(0xA11CE);

    uint256 internal delivered; // index of next callback to deliver
    uint256 internal logCounter;

    function setUp() public {
        vm.warp(1_800_000_000);
        // etch the mock system contract at the hard-coded system address
        MockSystem impl = new MockSystem();
        vm.etch(SYSTEM_ADDR, address(impl).code);
        sys = MockSystem(payable(SYSTEM_ADDR));

        rc = new MeckReactive();

        tBase = new MeckToken(IPayable(PROXY_BASE), address(rc));
        tUni = new MeckToken(IPayable(PROXY_UNI), address(rc));
        brBase = new MeckBridge(IPayable(PROXY_BASE), address(rc), tBase);
        brUni = new MeckBridge(IPayable(PROXY_UNI), address(rc), tUni);
        tBase.setBridge(address(brBase));
        tUni.setBridge(address(brUni));
        brBase.setRelayer(relayer);
        brUni.setRelayer(relayer);

        rc.register(BASE, address(tBase), address(brBase));
        rc.register(UNI, address(tUni), address(brUni));

        tBase.mint(attacker, 1_000_000e6);
        tUni.mint(accomplice, 10e6);
    }

    // ------------------------------------------------------------- harness
    function _topic0(string memory sig) internal pure returns (uint256) {
        return uint256(keccak256(bytes(sig)));
    }

    /// @dev Turn the logs recorded since `vm.recordLogs()` into reactive transactions.
    function _relay(Vm.Log[] memory logs, uint256 chainId, address token, address bridge) internal {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != token && l.emitter != bridge) continue;
            bytes32 t0 = l.topics[0];
            // only the events MeckReactive subscribes to
            if (
                t0 != keccak256("Blocked(address,uint64,bytes32)") && t0 != keccak256("Unblocked(address,uint64)")
                    && t0 != keccak256("BridgeOut(bytes32,address,address,uint256,uint256,uint64)")
                    && t0 != keccak256("BridgeIn(bytes32,address,address,uint256,uint64)")
                    && t0 != keccak256("Held(bytes32,address,address,uint256,bytes32)")
            ) continue;
            IReactive.LogRecord memory r = IReactive.LogRecord({
                chainId: chainId,
                contractAddress: l.emitter,
                topic0: uint256(t0),
                topic1: l.topics.length > 1 ? uint256(l.topics[1]) : 0,
                topic2: l.topics.length > 2 ? uint256(l.topics[2]) : 0,
                topic3: 0,
                data: l.data,
                blockNumber: block.number,
                opCode: 0,
                blockHash: 0,
                txHash: uint256(keccak256(abi.encode(block.timestamp, ++logCounter))),
                logIndex: i
            });
            vm.prank(SYSTEM_ADDR);
            rc.react(r);
        }
    }

    function _relayBase(Vm.Log[] memory logs) internal {
        _relay(logs, BASE, address(tBase), address(brBase));
    }

    function _relayUni(Vm.Log[] memory logs) internal {
        _relay(logs, UNI, address(tUni), address(brUni));
    }

    /// @dev Deliver every pending callback the way Reactive's proxy would: from the chain's proxy,
    ///      with the first payload argument overwritten by the reactive contract's address.
    function _deliver() internal {
        uint256 n = sys.count();
        for (uint256 i = delivered; i < n; ++i) {
            MockSystem.Recorded memory c = sys.get(i);
            bytes memory p = c.payload;
            uint256 rcWord = uint256(uint160(c.sender));
            assembly {
                mstore(add(p, 36), rcWord) // payload[4:36] = first argument
            }
            vm.prank(c.chainId == BASE ? PROXY_BASE : PROXY_UNI);
            (bool ok,) = c.recipient.call{gas: c.gasLimit}(p);
            assertTrue(ok, "callback reverted");
        }
        delivered = n;
    }

    // ------------------------------------------------------- token basics
    function test_blockedAccountCannotSendOrReceive() public {
        tBase.mint(alice, 100e6);
        tBase.blockAccount(attacker, "SANCTION");
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(MeckToken.AccountBlocked.selector, attacker));
        tBase.transfer(alice, 1e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MeckToken.AccountBlocked.selector, attacker));
        tBase.transfer(attacker, 1e6);
    }

    function test_onlyIssuerCanBlock() public {
        vm.prank(alice);
        vm.expectRevert(MeckToken.NotIssuer.selector);
        tBase.blockAccount(attacker, "X");
    }

    // ----------------------------------------------------- 1. mirror
    function test_freezeOnBaseIsMirroredToUnichain() public {
        vm.recordLogs();
        tBase.blockAccount(attacker, "SANCTION");
        _relayBase(vm.getRecordedLogs());

        assertEq(rc.chainCount(), 2);
        assertEq(sys.count(), 1, "one mirror callback");
        _deliver();

        assertTrue(tUni.isBlocked(attacker), "mirrored");
        (, uint64 stamp,) = tUni.status(attacker);
        assertEq(stamp, uint64(block.timestamp));
    }

    function test_mirrorDoesNotEchoBack() public {
        vm.recordLogs();
        tBase.blockAccount(attacker, "SANCTION");
        _relayBase(vm.getRecordedLogs());
        vm.recordLogs();
        _deliver();
        _relayUni(vm.getRecordedLogs()); // Mirrored is not subscribed; nothing may happen
        assertEq(sys.count(), 1, "no echo");
    }

    function test_unfreezePropagates() public {
        vm.recordLogs();
        tBase.blockAccount(attacker, "SANCTION");
        _relayBase(vm.getRecordedLogs());
        _deliver();
        assertTrue(tUni.isBlocked(attacker));

        vm.warp(block.timestamp + 60);
        vm.recordLogs();
        tBase.unblockAccount(attacker);
        _relayBase(vm.getRecordedLogs());
        _deliver();
        assertFalse(tUni.isBlocked(attacker));
    }

    function test_duplicateLogIsIgnored() public {
        vm.recordLogs();
        tBase.blockAccount(attacker, "SANCTION");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // relay the same origin log twice with identical tx hash / index
        IReactive.LogRecord memory r = IReactive.LogRecord({
            chainId: BASE,
            contractAddress: address(tBase),
            topic0: uint256(logs[0].topics[0]),
            topic1: uint256(logs[0].topics[1]),
            topic2: 0,
            topic3: 0,
            data: logs[0].data,
            blockNumber: 1,
            opCode: 0,
            blockHash: 0,
            txHash: 0xabc,
            logIndex: 0
        });
        vm.startPrank(SYSTEM_ADDR);
        rc.react(r);
        rc.react(r);
        vm.stopPrank();
        assertEq(sys.count(), 1);
    }

    // ---------------------------------------------- authentication
    function test_reactOnlyFromSystem() public {
        IReactive.LogRecord memory r;
        vm.expectRevert();
        rc.react(r);
    }

    function test_mirrorRejectsNonProxyAndWrongReactive() public {
        vm.expectRevert(); // not the proxy
        tUni.mirror(address(rc), attacker, true, 1, "X");
        vm.prank(PROXY_UNI);
        vm.expectRevert(); // proxy, but the injected sender is not our reactive contract
        tUni.mirror(address(0xBAD), attacker, true, 1, "X");
    }

    function test_quarantineRejectsNonProxy() public {
        vm.expectRevert();
        brUni.quarantine(address(rc), bytes32(uint256(1)));
    }

    // ----------------------------------------- stale / ordering
    function test_staleMirrorIsIgnored() public {
        // Unichain already holds a newer issuer decision than the mirrored block arriving late.
        vm.warp(block.timestamp + 100);
        tUni.unblockAccount(attacker); // stamp = now
        vm.prank(PROXY_UNI);
        tUni.mirror(address(rc), attacker, true, uint64(block.timestamp - 50), "OLD");
        assertFalse(tUni.isBlocked(attacker), "older block must not override a newer unblock");
    }

    function testFuzz_convergesToNewestDecision(uint16 delta, bool deliverReverse) public {
        // A blocks at t0 on Base; B unblocks at t0+delta on Unichain. Whatever the delivery order,
        // both chains must end in the state of the newest action; a tie resolves to BLOCKED.
        delta = uint16(bound(delta, 0, 600));
        vm.recordLogs();
        tBase.blockAccount(attacker, "SANCTION");
        Vm.Log[] memory a = vm.getRecordedLogs();

        vm.warp(block.timestamp + delta);
        vm.recordLogs();
        tUni.unblockAccount(attacker);
        Vm.Log[] memory b = vm.getRecordedLogs();

        if (deliverReverse) {
            _relayUni(b);
            _relayBase(a);
        } else {
            _relayBase(a);
            _relayUni(b);
        }
        _deliver();

        bool expectBlocked = delta == 0;
        assertEq(tBase.isBlocked(attacker), expectBlocked, "base");
        assertEq(tUni.isBlocked(attacker), expectBlocked, "uni");
    }

    // -------------------------------------------- 2. in-flight: quarantine
    function test_inFlightTransferIsQuarantinedAndHeld() public {
        // Attacker bridges Base -> Unichain; RSC sees the BridgeOut.
        vm.recordLogs();
        vm.prank(attacker);
        bytes32 id = brBase.bridgeOut(500_000e6, UNI, accomplice);
        _relayBase(vm.getRecordedLogs());
        assertEq(sys.count(), 0, "nothing to do yet");

        // 2s later the issuer freezes the attacker on Base.
        vm.warp(block.timestamp + 2);
        vm.recordLogs();
        tBase.blockAccount(attacker, "EXPLOIT");
        _relayBase(vm.getRecordedLogs());
        assertEq(sys.count(), 2, "mirror + quarantine");
        _deliver();
        assertTrue(brUni.quarantined(id));

        // The issuer's relayer then tries to deliver: funds are held, not minted.
        uint256 before = tUni.balanceOf(accomplice);
        vm.prank(relayer);
        brUni.deliver(id, attacker, accomplice, 500_000e6);
        assertEq(tUni.balanceOf(accomplice), before, "nothing minted");
        (,, uint256 amt, bool open) = brUni.held(id);
        assertEq(amt, 500_000e6);
        assertTrue(open);
    }

    function test_heldTransferCanBeResolvedByIssuerOnly() public {
        vm.recordLogs();
        vm.prank(attacker);
        bytes32 id = brBase.bridgeOut(10e6, UNI, alice);
        _relayBase(vm.getRecordedLogs());
        vm.recordLogs();
        tBase.blockAccount(attacker, "EXPLOIT");
        _relayBase(vm.getRecordedLogs());
        _deliver();
        vm.prank(relayer);
        brUni.deliver(id, attacker, alice, 10e6);

        vm.prank(alice);
        vm.expectRevert(MeckBridge.NotIssuer.selector);
        brUni.resolve(id, true);

        brUni.resolve(id, true);
        assertEq(tUni.balanceOf(alice), 10e6);
        vm.expectRevert(MeckBridge.NotHeld.selector);
        brUni.resolve(id, true);
    }

    // ------------------------------------------------- 3. taint-follow
    function test_alreadyDeliveredFundsTaintTheRecipient() public {
        vm.recordLogs();
        vm.prank(attacker);
        bytes32 id = brBase.bridgeOut(500_000e6, UNI, accomplice);
        _relayBase(vm.getRecordedLogs());

        // The relayer wins the race: funds are minted on Unichain before any freeze lands.
        vm.recordLogs();
        vm.prank(relayer);
        brUni.deliver(id, attacker, accomplice, 500_000e6);
        _relayUni(vm.getRecordedLogs());
        assertEq(tUni.balanceOf(accomplice), 500_000e6 + 10e6);

        vm.warp(block.timestamp + 2);
        vm.recordLogs();
        tBase.blockAccount(attacker, "EXPLOIT");
        _relayBase(vm.getRecordedLogs());
        _deliver();

        assertTrue(tUni.isBlocked(attacker), "attacker mirrored");
        assertTrue(tUni.isBlocked(accomplice), "recipient tainted");
        (bool flagged,) = rc.flags(accomplice);
        assertTrue(flagged, "follows the money");
        vm.prank(accomplice);
        vm.expectRevert(abi.encodeWithSelector(MeckToken.AccountBlocked.selector, accomplice));
        tUni.transfer(alice, 1);
        (,,,,, MeckReactive.TStatus st) = rc.transfers(id);
        assertEq(uint8(st), uint8(MeckReactive.TStatus.Tainted));
    }

    function test_taintedRecipientCannotBridgeOnward() public {
        // Taint the accomplice, then check a later onward bridge-out is caught at the RSC level too.
        test_alreadyDeliveredFundsTaintTheRecipient();
        // The accomplice is blocked on Unichain, so the burn itself reverts.
        vm.prank(accomplice);
        vm.expectRevert(abi.encodeWithSelector(MeckToken.AccountBlocked.selector, accomplice));
        brUni.bridgeOut(1e6, BASE, accomplice);
    }

    // ---------------------- late BridgeOut from an account frozen elsewhere
    function test_bridgeOutFromFlaggedSenderOnLaggingChainIsQuarantinedAtOnce() public {
        // Freeze on Base is observed by the RSC, but the Unichain mirror has not landed yet.
        vm.recordLogs();
        tBase.blockAccount(accomplice, "EXPLOIT");
        _relayBase(vm.getRecordedLogs()); // callback recorded, deliberately NOT delivered yet
        uint256 pending = sys.count();

        // The accomplice bridges Unichain -> Base inside that window (not blocked on Unichain yet).
        vm.recordLogs();
        vm.prank(accomplice);
        bytes32 id = brUni.bridgeOut(5e6, BASE, accomplice);
        _relayUni(vm.getRecordedLogs());
        assertEq(sys.count(), pending + 1, "immediate quarantine");

        _deliver();
        assertTrue(brBase.quarantined(id));
        vm.prank(relayer);
        brBase.deliver(id, accomplice, accomplice, 5e6);
        assertEq(tBase.balanceOf(accomplice), 0);
    }

    function test_deliverHoldsWhenSourceSenderBlockedOnDestinationAlready() public {
        vm.recordLogs();
        vm.prank(attacker);
        bytes32 id = brBase.bridgeOut(1e6, UNI, alice);
        _relayBase(vm.getRecordedLogs());
        vm.recordLogs();
        tBase.blockAccount(attacker, "X");
        // mirror lands via issuer directly on Unichain (state check path, no quarantine needed)
        tUni.blockAccount(attacker, "X");
        vm.prank(relayer);
        brUni.deliver(id, attacker, alice, 1e6);
        assertEq(tUni.balanceOf(alice), 0);
    }

    function test_quarantineAfterDeliveryIsReportedNotApplied() public {
        vm.recordLogs();
        vm.prank(attacker);
        bytes32 id = brBase.bridgeOut(1e6, UNI, alice);
        vm.getRecordedLogs();
        vm.prank(relayer);
        brUni.deliver(id, attacker, alice, 1e6);
        vm.prank(PROXY_UNI);
        brUni.quarantine(address(rc), id);
        assertFalse(brUni.quarantined(id));
    }

    // ---------------------------------------- unrelated money is untouched
    function test_oldTransfersOutsideLookbackAreNotSwept() public {
        vm.recordLogs();
        vm.prank(attacker);
        brBase.bridgeOut(1e6, UNI, alice);
        _relayBase(vm.getRecordedLogs());

        vm.warp(block.timestamp + rc.LOOKBACK() + 10);
        vm.recordLogs();
        tBase.blockAccount(attacker, "LATE");
        _relayBase(vm.getRecordedLogs());
        assertEq(sys.count(), 1, "mirror only");
    }

    // ------------------------------------------------------------- gas
    /// @dev Worst case for one freeze: the sender has 4 recent transfers (2 still in flight -> quarantine,
    ///      2 already delivered -> taint) plus the mirror to the other chain = 5 callbacks in one react().
    function test_worstCaseReactStaysUnderTheGasCap() public {
        bytes32[4] memory ids;
        for (uint256 i; i < 4; ++i) {
            vm.recordLogs();
            vm.prank(attacker);
            ids[i] = brBase.bridgeOut(1e6, UNI, address(uint160(0x1000 + i)));
            _relayBase(vm.getRecordedLogs());
        }
        for (uint256 i; i < 2; ++i) {
            vm.recordLogs();
            vm.prank(relayer);
            brUni.deliver(ids[i], attacker, address(uint160(0x1000 + i)), 1e6);
            _relayUni(vm.getRecordedLogs());
        }

        // swap in the lean system contract so only MeckReactive's own work is measured
        LeanMockSystem lean = new LeanMockSystem();
        vm.etch(SYSTEM_ADDR, address(lean).code);

        vm.recordLogs();
        tBase.blockAccount(attacker, "EXPLOIT");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        IReactive.LogRecord memory r = IReactive.LogRecord({
            chainId: BASE,
            contractAddress: address(tBase),
            topic0: uint256(logs[0].topics[0]),
            topic1: uint256(logs[0].topics[1]),
            topic2: 0,
            topic3: 0,
            data: logs[0].data,
            blockNumber: 1,
            opCode: 0,
            blockHash: 0,
            txHash: 0xfee,
            logIndex: 0
        });

        vm.recordLogs();
        vm.prank(SYSTEM_ADDR);
        uint256 g = gasleft();
        rc.react(r);
        uint256 used = g - gasleft();
        Vm.Log[] memory out = vm.getRecordedLogs();

        uint256 requested;
        for (uint256 i; i < out.length; ++i) {
            if (out[i].topics[0] == keccak256("CallbackRequested(uint256,address,uint64,bytes)")) requested++;
        }
        emit log_named_uint("worst-case react() gas (excl. real callback-request cost)", used);
        assertEq(requested, 1 + 2 + 2, "1 mirror + 2 quarantines + 2 taints");
        assertLt(used, 600_000, "must leave headroom under the 900k Omni cap for 5 real callback requests");
    }
}
