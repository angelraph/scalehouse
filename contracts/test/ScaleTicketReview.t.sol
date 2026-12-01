// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ScaleTicket} from "../src/ScaleTicket.sol";

contract ReviewUSDC is ERC20 {
    constructor() ERC20("Review USD", "rUSD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// transferFrom reverts when the recipient is blocklisted (USDC-style blocklist).
contract ReviewBlocklistUSDC is ReviewUSDC {
    mapping(address => bool) public blocked;

    function setBlocked(address who, bool b) external {
        blocked[who] = b;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        require(!blocked[to], "ReviewUSDC: recipient blocklisted");
        return super.transferFrom(from, to, value);
    }
}

/// Malicious token. It is also made the house's agent in the reentrancy tests, so the ONLY thing
/// standing between its callback and a second `release` is the reentrancy lock.
/// On the first `transferFrom` after `arm`, it calls `release` on the ticket contract again.
contract ReviewReentrantUSDC is ReviewUSDC {
    ScaleTicket public target;
    uint256 public ticketId;
    address public payee;
    uint256 public amount;
    bool public armed;
    bool public propagate; // true: bubble the inner revert up; false: swallow it
    uint256 public reentries;
    bool public innerPaid;
    bytes public innerRevert;

    function arm(ScaleTicket t, uint256 id, address p, uint256 a, bool prop) external {
        target = t;
        ticketId = id;
        payee = p;
        amount = a;
        propagate = prop;
        armed = true;
    }

    /// The token (as the house agent) starts the release.
    function kick() external returns (bool paid, ScaleTicket.Reason reason) {
        return target.release(ticketId, payee, amount, bytes32(0));
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (armed) {
            armed = false;
            reentries++;
            try target.release(ticketId, payee, amount, bytes32(0)) returns (bool p, ScaleTicket.Reason) {
                innerPaid = p;
            } catch (bytes memory err) {
                innerRevert = err;
                if (propagate) {
                    assembly {
                        revert(add(err, 32), mload(err))
                    }
                }
            }
        }
        return super.transferFrom(from, to, value);
    }
}

/// Configurable hostile / quirky token for F-14, F-15 and F-17.
/// Each of balanceOf / allowance / transferFrom can behave normally, revert, burn all gas
/// (infinite loop) or (balanceOf / allowance only) return undecodable data.
/// `xferTarget` (if non-zero) restricts the transferFrom misbehaviour to one recipient, so the
/// payee leg and the levy leg can be broken independently. `feeBps` makes it fee-on-transfer.
contract ReviewHostileUSDC is ReviewUSDC {
    enum Mode {
        Normal,
        Revert,
        Burn,
        Garbage
    }

    Mode public balMode;
    Mode public allowMode;
    Mode public xferMode;
    address public xferTarget;
    uint256 public feeBps;

    function setModes(Mode b, Mode a, Mode x) external {
        balMode = b;
        allowMode = a;
        xferMode = x;
    }

    function setXferTarget(address who) external {
        xferTarget = who;
    }

    function setFeeBps(uint256 bps) external {
        feeBps = bps;
    }

    function _spin() internal pure {
        uint256 i;
        while (true) {
            unchecked {
                ++i;
            }
        }
    }

    function _garbage() internal pure {
        assembly {
            mstore(0, 1)
            return(0, 1)
        }
    }

    function balanceOf(address a) public view override returns (uint256) {
        if (balMode == Mode.Revert) revert("hostile: balanceOf");
        if (balMode == Mode.Burn) _spin();
        if (balMode == Mode.Garbage) _garbage();
        return super.balanceOf(a);
    }

    function allowance(address o, address s) public view override returns (uint256) {
        if (allowMode == Mode.Revert) revert("hostile: allowance");
        if (allowMode == Mode.Burn) _spin();
        if (allowMode == Mode.Garbage) _garbage();
        return super.allowance(o, s);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (xferTarget == address(0) || to == xferTarget) {
            if (xferMode == Mode.Revert) revert("hostile: transferFrom");
            if (xferMode == Mode.Burn) _spin();
        }
        _spendAllowance(from, msg.sender, value);
        _transfer(from, to, value);
        if (feeBps > 0) _burn(to, (value * feeBps) / 10_000); // recipient receives less than `value`
        return true;
    }
}

/// Slow-failing token (F-17): the chosen leg does real work for `burnGas` gas and then reverts
/// cleanly with a reason. That is a genuine slow token failure, not gas starvation.
contract ReviewSlowFailUSDC is ReviewUSDC {
    uint8 public slowLeg; // 0 none, 1 balanceOf, 2 allowance, 3 transferFrom
    uint256 public burnGas = 300_000;

    function setSlow(uint8 leg, uint256 gasToBurn) external {
        slowLeg = leg;
        burnGas = gasToBurn;
    }

    function _slowRevert() internal view {
        uint256 start = gasleft();
        while (start - gasleft() < burnGas) {}
        revert("slow: clean revert");
    }

    function balanceOf(address a) public view override returns (uint256) {
        if (slowLeg == 1) _slowRevert();
        return super.balanceOf(a);
    }

    function allowance(address o, address s) public view override returns (uint256) {
        if (slowLeg == 2) _slowRevert();
        return super.allowance(o, s);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (slowLeg == 3) _slowRevert();
        return super.transferFrom(from, to, value);
    }
}

contract ScaleTicketReviewTest is Test {
    ScaleTicket st;
    ReviewUSDC usdc;

    address admin = makeAddr("admin");
    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address clerk = makeAddr("clerk");
    address supplier = makeAddr("supplier");
    address other = makeAddr("other");
    address witness;
    uint256 witnessKey;

    uint256 house;
    bytes32 constant RICE = keccak256("rice-bag");
    bytes32 constant PENNY = keccak256("penny-rate"); // unit price 1 base unit
    uint128 constant PRICE = 2_000_000;
    uint128 constant MAX_TICKET = 50_000_000;
    uint128 constant DAILY_CAP = 100_000_000;

    function setUp() public {
        (witness, witnessKey) = makeAddrAndKey("witness");
        st = new ScaleTicket(admin);
        usdc = new ReviewUSDC();
        _setUpHouse(IERC20(address(usdc)));
    }

    function _setUpHouse(IERC20 token) internal {
        ReviewUSDC(address(token)).mint(owner, 1_000_000_000);
        vm.startPrank(owner);
        house = st.createHouse(token, "Review House", MAX_TICKET, DAILY_CAP, 200); // 2%
        st.setAgent(house, agent);
        st.setRoles(house, clerk, st.ROLE_ISSUER());
        st.setRoles(house, witness, st.ROLE_WITNESS());
        st.setRate(house, RICE, PRICE, uint64(block.timestamp + 30 days), true, "Rice");
        st.setRate(house, PENNY, 1, uint64(block.timestamp + 30 days), true, "Penny");
        token.approve(address(st), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ helpers

    function _cutRate(bytes32 rate, uint64 qty, bytes32 evidence) internal returns (uint256 id) {
        vm.prank(clerk);
        id = st.cut(house, supplier, rate, qty, evidence);
    }

    function _cut(uint64 qty, bytes32 evidence) internal returns (uint256 id) {
        id = _cutRate(RICE, qty, evidence);
    }

    function _status(uint256 id) internal view returns (ScaleTicket.Status s) {
        (,,,,,,,,,,, s) = st.tickets(id);
    }

    function _sign(uint256 id, uint64 observed, uint256 deadline) internal view returns (bytes memory sig, bytes32 digest) {
        digest = st.confirmDigest(id, observed, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(witnessKey, digest);
        sig = abi.encodePacked(r, s, v);
    }

    function _submit(uint256 id, uint64 observed, uint256 deadline) internal returns (bytes32 digest) {
        bytes memory sig;
        (sig, digest) = _sign(id, observed, deadline);
        vm.prank(other);
        st.confirmBySig(id, observed, witness, deadline, sig);
    }

    function _expectReplay(uint256 id, uint64 observed, uint256 deadline, bytes memory sig) internal {
        vm.prank(other);
        vm.expectRevert(ScaleTicket.SignatureAlreadyUsed.selector);
        st.confirmBySig(id, observed, witness, deadline, sig);
    }

    // ============================================================ F-01

    function test_F01_replayAfterFreezeAndReopenReverts() public {
        uint256 id = _cut(10_000, keccak256("f01-a"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig, bytes32 digest) = _sign(id, 9_000, deadline); // 10% short -> freezes
        assertFalse(st.usedConfirmDigest(digest));

        vm.prank(other);
        st.confirmBySig(id, 9_000, witness, deadline, sig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
        assertTrue(st.usedConfirmDigest(digest));

        vm.prank(owner);
        st.reopen(id, keccak256("review"));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Open));

        // F-12: the round changed on reopen, so the old signature no longer verifies at all.
        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 9_000, witness, deadline, sig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Open), "replay must not change ticket");
        assertTrue(st.usedConfirmDigest(digest), "old digest stays burned");
    }

    function test_F01_freshSignatureWithNewDeadlineWorksAfterReopen() public {
        uint256 id = _cut(10_000, keccak256("f01-b"));
        uint256 d1 = block.timestamp + 1 hours;
        (bytes memory sig1, bytes32 digest1) = _sign(id, 9_000, d1);
        vm.prank(other);
        st.confirmBySig(id, 9_000, witness, d1, sig1);
        vm.prank(owner);
        st.reopen(id, bytes32(0));

        // same reading, new deadline -> different digest -> accepted (freezes again)
        uint256 d2 = d1 + 1;
        bytes32 digest2 = _submit(id, 9_000, d2);
        assertTrue(digest1 != digest2);
        assertTrue(st.usedConfirmDigest(digest2));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));

        // reopen again, now a fresh in-tolerance reading confirms
        vm.prank(owner);
        st.reopen(id, bytes32(0));
        bytes32 digest3 = _submit(id, 10_000, d1 + 2);
        assertTrue(st.usedConfirmDigest(digest3));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(st.grossOf(id), 20_000_000);
    }

    function test_F01_replayOfAcceptedSignatureWhileConfirmedReverts() public {
        uint256 id = _cut(10_000, keccak256("f01-c"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig, bytes32 digest) = _sign(id, 10_000, deadline);
        vm.prank(other);
        st.confirmBySig(id, 10_000, witness, deadline, sig);
        assertTrue(st.usedConfirmDigest(digest));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));

        _expectReplay(id, 10_000, deadline, sig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
    }

    function test_F01_replayAfterVoidReverts() public {
        uint256 id = _cut(10_000, keccak256("f01-d"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig, bytes32 digest) = _sign(id, 10_000, deadline);
        vm.prank(other);
        st.confirmBySig(id, 10_000, witness, deadline, sig);

        vm.prank(owner);
        st.voidTicket(id, bytes32(0));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Voided));

        _expectReplay(id, 10_000, deadline, sig);
        assertTrue(st.usedConfirmDigest(digest));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Voided));
    }

    function test_F01_replayAfterPaidReverts() public {
        uint256 id = _cut(10_000, keccak256("f01-e"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig,) = _sign(id, 10_000, deadline);
        vm.prank(other);
        st.confirmBySig(id, 10_000, witness, deadline, sig);
        vm.prank(agent);
        (bool paid,) = st.release(id, supplier, 20_000_000, bytes32(0));
        assertTrue(paid);

        _expectReplay(id, 10_000, deadline, sig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
        assertEq(usdc.balanceOf(supplier), 20_000_000);
    }

    function test_F01_badSignatureDoesNotBurnDigest() public {
        uint256 id = _cut(10_000, keccak256("f01-f"));
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = st.confirmDigest(id, 10_000, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("not-the-witness")), digest);

        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 10_000, witness, deadline, abi.encodePacked(r, s, v));
        assertFalse(st.usedConfirmDigest(digest));

        // the genuine signature still works afterwards
        _submit(id, 10_000, deadline);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
    }

    function test_F01_expiredSignatureStillReverts() public {
        uint256 id = _cut(10_000, keccak256("f01-g"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig, bytes32 digest) = _sign(id, 10_000, deadline);
        skip(2 hours);
        vm.prank(other);
        vm.expectRevert(ScaleTicket.SignatureExpired.selector);
        st.confirmBySig(id, 10_000, witness, deadline, sig);
        assertFalse(st.usedConfirmDigest(digest));
    }

    // ============================================================ F-02 (renounce while paused; now subsumed by F-13)

    function test_F02_renounceWhilePausedReverts() public {
        vm.startPrank(admin);
        st.pause();
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        vm.stopPrank();
        assertEq(st.owner(), admin);
        assertTrue(st.paused());
    }

    function test_F02_adminCanStillUnpauseAfterFailedRenounce() public {
        vm.startPrank(admin);
        st.pause();
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        st.unpause();
        vm.stopPrank();
        assertFalse(st.paused());
        assertEq(st.owner(), admin);
    }

    function test_F02_renounceWhenNotPausedAlsoReverts() public {
        vm.prank(admin);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        assertEq(st.owner(), admin);
    }

    function test_F02_renounceAfterUnpauseAlsoReverts() public {
        vm.startPrank(admin);
        st.pause();
        st.unpause();
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        vm.stopPrank();
        assertEq(st.owner(), admin);
    }

    function test_F02_nonAdminGetsRenounceDisabled() public {
        vm.prank(other);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();

        vm.prank(admin);
        st.pause();
        vm.prank(other);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        assertEq(st.owner(), admin);
    }

    // ============================================================ F-13 (renounceOwnership always disabled)

    function test_F13_renounceAlwaysRevertsForEveryCallerAndPauseState() public {
        address[3] memory callers = [admin, other, owner]; // owner = a house owner, not the protocol admin
        for (uint256 p = 0; p < 2; p++) {
            for (uint256 i = 0; i < callers.length; i++) {
                vm.prank(callers[i]);
                vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
                st.renounceOwnership();
                assertEq(st.owner(), admin);
            }
            if (p == 0) {
                vm.prank(admin);
                st.pause();
            }
        }
        assertTrue(st.paused());
    }

    function testFuzz_F13_renounceRevertsForAnyCaller(address caller, bool pausedState) public {
        if (pausedState) {
            vm.prank(admin);
            st.pause();
        }
        vm.prank(caller);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        assertEq(st.owner(), admin);
        assertEq(st.paused(), pausedState);
    }

    function test_F13_pendingOwnerUnchangedByRenounceAttempt() public {
        vm.prank(admin);
        st.transferOwnership(other);
        vm.prank(admin);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        assertEq(st.owner(), admin);
        assertEq(st.pendingOwner(), other);
    }

    function test_F13_twoStepTransferStillWorks() public {
        address newAdmin = makeAddr("newAdmin");
        vm.prank(admin);
        st.transferOwnership(newAdmin);
        assertEq(st.owner(), admin, "owner unchanged until accepted");
        assertEq(st.pendingOwner(), newAdmin);

        vm.prank(newAdmin);
        st.acceptOwnership();
        assertEq(st.owner(), newAdmin);
        assertEq(st.pendingOwner(), address(0));

        // new owner can pause / unpause
        vm.prank(newAdmin);
        st.pause();
        assertTrue(st.paused());
        vm.prank(newAdmin);
        st.unpause();
        assertFalse(st.paused());

        // old owner cannot
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, admin));
        st.pause();
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, admin));
        st.unpause();
    }

    function test_F13_nonPendingCannotAcceptOwnership() public {
        vm.prank(admin);
        st.transferOwnership(other);
        vm.prank(supplier);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, supplier));
        st.acceptOwnership();
        assertEq(st.owner(), admin);
    }

    function test_F13_pauseStillWorksAfterFailedRenounce() public {
        vm.startPrank(admin);
        vm.expectRevert(ScaleTicket.RenounceDisabled.selector);
        st.renounceOwnership();
        st.pause();
        vm.stopPrank();
        assertTrue(st.paused());

        // pause is actually effective: cutting a ticket reverts while the protocol is paused
        vm.prank(clerk);
        vm.expectRevert(ScaleTicket.HouseIsPaused.selector);
        st.cut(house, supplier, RICE, 10_000, keccak256("f13-paused"));
    }


    // ============================================================ F-03

    function test_F03_zeroGrossConfirmationFreezes() public {
        uint256 id = _cutRate(PENNY, 1_000, keccak256("f03-a")); // claimed gross = 1
        assertEq(st.grossOf(id), 1);

        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.TicketFrozen(id, house, ScaleTicket.Reason.QuantityMismatch, witness, bytes32(0));
        vm.prank(witness);
        st.confirm(id, 999); // within 2% tolerance, but 999 * 1 / 1000 == 0

        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
    }

    function test_F03_zeroGrossReleaseNeverPays() public {
        uint256 id = _cutRate(PENNY, 1_000, keccak256("f03-b"));
        vm.prank(witness);
        st.confirm(id, 999);

        vm.prank(agent);
        (bool paid, ScaleTicket.Reason reason) = st.release(id, supplier, 0, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TicketFrozen));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
        assertEq(usdc.balanceOf(supplier), 0);
    }

    function test_F03_zeroGrossViaSignatureAlsoFreezes() public {
        uint256 id = _cutRate(PENNY, 1_000, keccak256("f03-c"));
        _submit(id, 999, block.timestamp + 1 hours);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
    }

    function test_F03_ownerCanReopenThenReconfirm() public {
        uint256 id = _cutRate(PENNY, 1_000, keccak256("f03-d"));
        vm.prank(witness);
        st.confirm(id, 999);

        vm.prank(owner);
        st.reopen(id, keccak256("recount"));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Open));

        vm.prank(witness);
        st.confirm(id, 1_000);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));

        vm.prank(agent);
        (bool paid,) = st.release(id, supplier, 1, bytes32(0));
        assertTrue(paid);
        assertEq(usdc.balanceOf(supplier), 1);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
    }

    function test_F03_boundaryGrossExactlyOneStillConfirms() public {
        // widen tolerance to 20%: claimed 1200 (gross 1), observed 1000 -> gross exactly 1
        vm.prank(owner);
        st.setLimits(house, MAX_TICKET, DAILY_CAP, 2000);
        uint256 id = _cutRate(PENNY, 1_200, keccak256("f03-e"));
        vm.prank(witness);
        st.confirm(id, 1_000);

        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(st.grossOf(id), 1);

        vm.prank(agent);
        (bool paid,) = st.release(id, supplier, 1, bytes32(0));
        assertTrue(paid);
        assertEq(usdc.balanceOf(supplier), 1);
    }

    function test_F03_boundaryJustBelowOneFreezesWithWideTolerance() public {
        vm.prank(owner);
        st.setLimits(house, MAX_TICKET, DAILY_CAP, 2000);
        uint256 id = _cutRate(PENNY, 1_200, keccak256("f03-f"));
        vm.prank(witness);
        st.confirm(id, 999); // within 20% but gross 0
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
    }

    function test_F03_boundaryOneBaseUnitFromOneQuantityUnit() public {
        // price 1000 base units per unit; claimed/observed = 0.001 units -> gross exactly 1
        bytes32 r = keccak256("milli");
        vm.prank(owner);
        st.setRate(house, r, 1000, uint64(block.timestamp + 1 days), true, "milli");
        uint256 id = _cutRate(r, 1, keccak256("f03-g"));
        vm.prank(witness);
        st.confirm(id, 1);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(st.grossOf(id), 1);
    }

    function testFuzz_F03_noTicketReachesPaidWithZeroGross(uint128 price, uint64 claimed, uint64 observed, uint16 tol)
        public
    {
        price = uint128(bound(price, 1, 5_000));
        tol = uint16(bound(tol, 0, 2_000));
        uint256 minClaimed = (1000 + price - 1) / price; // ensures claimed gross >= 1
        claimed = uint64(bound(claimed, minClaimed, 200_000));
        observed = uint64(bound(observed, 0, 400_000));

        bytes32 r = keccak256("fuzz-rate");
        vm.startPrank(owner);
        st.setLimits(house, MAX_TICKET, DAILY_CAP, tol);
        st.setRate(house, r, price, uint64(block.timestamp + 1 days), true, "fuzz");
        vm.stopPrank();

        uint256 id = _cutRate(r, claimed, keccak256(abi.encode("f03-fuzz", price, claimed, observed, tol)));
        vm.prank(witness);
        st.confirm(id, observed);

        uint256 accepted = observed < claimed ? observed : claimed;
        if ((accepted * price) / 1000 == 0) {
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen), "zero gross must freeze");
        }

        uint256 gross = st.grossOf(id);
        vm.prank(agent);
        (bool paid,) = st.release(id, supplier, gross, bytes32(0));
        if (paid) {
            assertGt(gross, 0, "paid with zero gross");
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
            assertEq(usdc.balanceOf(supplier), gross);
        } else {
            assertEq(usdc.balanceOf(supplier), 0);
            assertTrue(_status(id) != ScaleTicket.Status.Paid);
        }
        if (_status(id) == ScaleTicket.Status.Paid) assertGt(usdc.balanceOf(supplier), 0);
    }

    // ============================================================ F-04 (release never reverts on transfer failure)

    uint256 constant GROSS_10K = 20_000_000; // 10_000 qty at PRICE

    function _blocklistHouse() internal returns (ReviewBlocklistUSDC token) {
        token = new ReviewBlocklistUSDC();
        _setUpHouse(IERC20(address(token))); // `house` now points at the blocklist-token house
    }

    function _setLevy(uint16 bps, address recipient) internal {
        vm.prank(owner);
        st.setLevy(house, bps, recipient);
    }

    function _release(uint256 id, uint256 amount, bytes32 rationale) internal returns (bool paid, ScaleTicket.Reason r) {
        vm.prank(agent);
        (paid, r) = st.release(id, supplier, amount, rationale);
    }

    function _settledAt(uint256 id) internal view returns (uint64 at) {
        (,,,,,,,,, , at,) = st.tickets(id);
    }

    function test_F04_reasonTransferFailedIsLastEnumValue() public pure {
        assertEq(uint256(uint8(ScaleTicket.Reason.TransferFailed)), 13);
        assertEq(uint256(uint8(ScaleTicket.Reason.PayeeMismatch)), 12);
    }

    function test_F04_blocklistedPayeeGivesPublicRefusalNoRevert() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        uint256 id = _confirmedTicket(keccak256("f04-a"));
        token.setBlocked(supplier, true);
        uint256 ownerBefore = token.balanceOf(owner);
        bytes32 why = keccak256("try");

        vm.recordLogs();
        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.TransferFailed, why);
        (bool paid, ScaleTicket.Reason reason) = _release(id, GROSS_10K, why);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TransferFailed));
        uint256 fromSt;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(st)) {
                fromSt++;
                assertEq(logs[i].topics[0], ScaleTicket.ReleaseRefused.selector);
            }
        }
        assertEq(fromSt, 1, "only the public refusal is emitted by the ticket contract");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(token), "no token Transfer happened");
        }
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(_settledAt(id), 0);
        assertEq(token.balanceOf(supplier), 0);
        assertEq(token.balanceOf(owner), ownerBefore);
        assertEq(st.spentToday(house), 0, "daily spend unchanged");
    }

    function test_F04_blocklistedLevyRecipientRefusesWithNoPartialPayment() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        address levyRcpt = makeAddr("levyRcpt");
        _setLevy(500, levyRcpt);
        uint256 id = _confirmedTicket(keccak256("f04-levy"));
        token.setBlocked(levyRcpt, true); // payee is fine, only the levy recipient is blocked
        uint256 ownerBefore = token.balanceOf(owner);

        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.TransferFailed, bytes32(0));
        (bool paid, ScaleTicket.Reason reason) = _release(id, GROSS_10K, bytes32(0));

        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TransferFailed));
        assertEq(token.balanceOf(supplier), 0, "payee leg rolled back");
        assertEq(token.balanceOf(owner), ownerBefore, "owner untouched");
        assertEq(token.balanceOf(levyRcpt), 0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(_settledAt(id), 0);
        assertEq(st.spentToday(house), 0);
    }

    function test_F04_normalPayeeStillPaysWithoutLevy() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        uint256 id = _confirmedTicket(keccak256("f04-c"));
        token.setBlocked(other, true); // someone else blocked, not the payee

        vm.expectEmit(true, true, true, true, address(st));
        emit ScaleTicket.TicketReleased(id, house, supplier, GROSS_10K, 0, bytes32(0));
        (bool paid, ScaleTicket.Reason reason) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.None));
        assertEq(token.balanceOf(supplier), GROSS_10K);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
        assertEq(st.spentToday(house), GROSS_10K);
    }

    function test_F04_normalPayeeStillPaysWithLevy() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        address levyRcpt = makeAddr("levyRcpt");
        _setLevy(500, levyRcpt); // 5% of 20_000_000 = 1_000_000
        uint256 id = _confirmedTicket(keccak256("f04-c2"));
        uint256 ownerBefore = token.balanceOf(owner);

        vm.expectEmit(true, true, true, true, address(st));
        emit ScaleTicket.TicketReleased(id, house, supplier, GROSS_10K, 1_000_000, bytes32(0));
        (bool paid,) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(token.balanceOf(supplier), 19_000_000);
        assertEq(token.balanceOf(levyRcpt), 1_000_000);
        assertEq(token.balanceOf(owner), ownerBefore - GROSS_10K);
        assertEq(st.spentToday(house), GROSS_10K, "daily spend counts gross");
    }

    function test_F04_ownerCanVoidStuckTicketAndFreeEvidence() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        bytes32 ev = keccak256("f04-b");
        uint256 id = _confirmedTicket(ev);
        token.setBlocked(supplier, true);

        (bool paid, ScaleTicket.Reason reason) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TransferFailed));

        vm.prank(owner);
        st.voidTicket(id, keccak256("payee blocklisted"));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Voided));
        assertEq(st.evidenceTicket(house, ev), 0, "evidence freed");

        // a voided ticket refuses afterwards
        (paid, reason) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TicketVoided));

        // the same evidence can back a corrected ticket
        uint256 id2 = _cut(10_000, ev);
        assertGt(id2, id);
    }

    function test_F04_ownerFixesLevyRecipientThenSameTicketReleases() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        address badRcpt = makeAddr("badRcpt");
        address goodRcpt = makeAddr("goodRcpt");
        _setLevy(1000, badRcpt); // 10% = 2_000_000
        uint256 id = _confirmedTicket(keccak256("f04-fix"));
        token.setBlocked(badRcpt, true);

        (bool paid, ScaleTicket.Reason reason) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.TransferFailed));

        _setLevy(1000, goodRcpt);
        (paid, reason) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.None));
        assertEq(token.balanceOf(supplier), 18_000_000);
        assertEq(token.balanceOf(goodRcpt), 2_000_000);
        assertEq(token.balanceOf(badRcpt), 0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
        assertEq(st.spentToday(house), GROSS_10K);
    }

    function test_F04_secondReleaseAfterFailureRetriesCleanly() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        uint256 id = _confirmedTicket(keccak256("f04-retry"));
        token.setBlocked(supplier, true);

        for (uint256 i = 0; i < 3; i++) {
            (bool p, ScaleTicket.Reason r) = _release(id, GROSS_10K, bytes32(i));
            assertFalse(p);
            assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
            assertEq(st.spentToday(house), 0);
        }

        token.setBlocked(supplier, false);
        (bool paid,) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(token.balanceOf(supplier), GROSS_10K);
        assertEq(st.spentToday(house), GROSS_10K);

        // and now it is paid exactly once
        (paid,) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(token.balanceOf(supplier), GROSS_10K);
    }

    function test_F04_executePayoutDirectCallRevertsNotSelf() public {
        address[4] memory callers = [agent, owner, supplier, other];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(ScaleTicket.NotSelf.selector);
            st.executePayout(IERC20(address(usdc)), owner, callers[i], 1, other, 0);
        }
        assertEq(usdc.balanceOf(supplier), 0);
        assertEq(usdc.balanceOf(other), 0);
    }

    function test_F04_reentrancyLockHoldsAndNoDoublePay_swallowedCallback() public {
        ReviewReentrantUSDC evil = new ReviewReentrantUSDC();
        _setUpHouse(IERC20(address(evil)));
        vm.prank(owner);
        st.setAgent(house, address(evil)); // the token is the agent: only the lock can stop the re-entry
        uint256 id = _confirmedTicket(keccak256("f04-re1"));
        evil.arm(st, id, supplier, GROSS_10K, false);
        uint256 ownerBefore = evil.balanceOf(owner);

        (bool paid, ScaleTicket.Reason reason) = evil.kick();

        assertEq(evil.reentries(), 1, "callback ran");
        assertFalse(evil.innerPaid(), "inner release did not pay");
        assertEq(bytes4(evil.innerRevert()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertTrue(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.None));
        assertEq(evil.balanceOf(supplier), GROSS_10K, "paid exactly once");
        assertEq(evil.balanceOf(owner), ownerBefore - GROSS_10K);
        assertEq(st.spentToday(house), GROSS_10K);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
    }

    function test_F04_reentrancyLockHoldsAndNoDoublePay_propagatedCallback() public {
        ReviewReentrantUSDC evil = new ReviewReentrantUSDC();
        _setUpHouse(IERC20(address(evil)));
        vm.prank(owner);
        st.setAgent(house, address(evil));
        uint256 id = _confirmedTicket(keccak256("f04-re2"));
        evil.arm(st, id, supplier, GROSS_10K, true);
        uint256 ownerBefore = evil.balanceOf(owner);

        // the inner revert makes transferFrom revert -> TransferFailed refusal, nothing moves
        for (uint256 i = 0; i < 2; i++) {
            (bool paid, ScaleTicket.Reason reason) = evil.kick();
            assertFalse(paid);
            assertEq(uint8(reason), uint8(ScaleTicket.Reason.TransferFailed));
            assertEq(evil.balanceOf(supplier), 0);
            assertEq(evil.balanceOf(owner), ownerBefore);
            assertEq(st.spentToday(house), 0);
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        }
    }

    function test_F04_dailyCapAccountingExactAfterFailedThenSuccessfulRelease() public {
        ReviewBlocklistUSDC token = _blocklistHouse();
        uint256 a = _confirmedTicket(keccak256("f04-cap-a"));
        token.setBlocked(supplier, true);
        (bool paid,) = _release(a, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(st.spentToday(house), 0);

        token.setBlocked(supplier, false);
        (paid,) = _release(a, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(st.spentToday(house), GROSS_10K, "counted once");

        // DAILY_CAP = 5 x 20M: four more fill it exactly, a sixth is over the cap.
        for (uint256 i = 0; i < 4; i++) {
            uint256 id = _confirmedTicket(keccak256(abi.encode("f04-cap", i)));
            (paid,) = _release(id, GROSS_10K, bytes32(0));
            assertTrue(paid, "within cap: failed attempt did not leak spend");
        }
        assertEq(st.spentToday(house), DAILY_CAP);
        uint256 last = _confirmedTicket(keccak256("f04-cap-last"));
        ScaleTicket.Reason r;
        (paid, r) = _release(last, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.OverDailyCap));
    }

    function testFuzz_F04_failedReleaseLeavesNoTraceThenRetrySucceeds(uint64 qty, uint16 levyBps) public {
        qty = uint64(bound(qty, 1_000, 25_000)); // gross 2M..50M, <= MAX_TICKET
        levyBps = uint16(bound(levyBps, 0, 1000));
        ReviewBlocklistUSDC token = _blocklistHouse();
        address levyRcpt = makeAddr("levyRcpt");
        if (levyBps > 0) _setLevy(levyBps, levyRcpt);

        uint256 id = _cut(qty, keccak256(abi.encode("f04-fuzz", qty, levyBps)));
        vm.prank(witness);
        st.confirm(id, qty);
        uint256 gross = st.grossOf(id);
        uint256 levy = (gross * levyBps) / 10_000;

        // block whichever leg exists
        token.setBlocked(levyBps > 0 ? levyRcpt : supplier, true);
        uint256 ownerBefore = token.balanceOf(owner);
        (bool paid, ScaleTicket.Reason r) = _release(id, gross, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
        assertEq(token.balanceOf(owner), ownerBefore);
        assertEq(token.balanceOf(supplier), 0);
        assertEq(token.balanceOf(levyRcpt), 0);
        assertEq(st.spentToday(house), 0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));

        token.setBlocked(levyBps > 0 ? levyRcpt : supplier, false);
        (paid,) = _release(id, gross, bytes32(0));
        assertTrue(paid);
        assertEq(token.balanceOf(supplier), gross - levy);
        assertEq(token.balanceOf(levyRcpt), levy);
        assertEq(token.balanceOf(owner), ownerBefore - gross);
        assertEq(st.spentToday(house), gross);
    }

    // ============================================================ F-10 (acceptHouse role separation)

    function _houseParties() internal view returns (address o, address p, address a) {
        (o, p, a,,,,,,,) = st.houses(house);
    }

    function test_F10_agentCannotAcceptHouseOwnership() public {
        vm.prank(owner);
        st.offerHouse(house, agent);

        vm.prank(agent);
        vm.expectRevert(ScaleTicket.RoleConflict.selector);
        st.acceptHouse(house);

        (address o, address p, address a) = _houseParties();
        assertEq(o, owner, "owner unchanged");
        assertEq(p, agent, "pendingOwner unchanged");
        assertEq(a, agent, "agent unchanged");

        // the previous owner still holds control
        vm.prank(owner);
        st.setHousePaused(house, true);
    }

    function test_F10_nonPendingStillGetsNotPendingOwnerFirst() public {
        vm.prank(owner);
        st.offerHouse(house, other);
        // the agent is not the pending owner -> NotPendingOwner (checked before RoleConflict)
        vm.prank(agent);
        vm.expectRevert(ScaleTicket.NotPendingOwner.selector);
        st.acceptHouse(house);
    }

    function test_F10_onlyPendingOwnerCanAccept() public {
        vm.prank(owner);
        st.offerHouse(house, other);
        vm.prank(supplier);
        vm.expectRevert(ScaleTicket.NotPendingOwner.selector);
        st.acceptHouse(house);
    }

    function test_F10_normalAcceptByNonAgentWorks() public {
        vm.prank(owner);
        st.offerHouse(house, other);

        vm.expectEmit(true, true, false, false, address(st));
        emit ScaleTicket.HouseOwnershipAccepted(house, other);
        vm.prank(other);
        st.acceptHouse(house);

        (address o, address p, address a) = _houseParties();
        assertEq(o, other);
        assertEq(p, address(0));
        assertEq(a, agent, "agent unchanged");

        vm.prank(owner);
        vm.expectRevert(ScaleTicket.NotHouseOwner.selector);
        st.setHousePaused(house, true);
        vm.prank(other);
        st.setHousePaused(house, true);
    }

    function test_F10_pendingOwnerThatIsNotAgentStillWorksAfterSetAgentChanges() public {
        vm.prank(owner);
        st.offerHouse(house, agent); // the (current) agent is offered ownership
        address newAgent = makeAddr("newAgent");
        vm.prank(owner);
        st.setAgent(house, newAgent); // agent changes: the pending owner is no longer the agent

        vm.prank(agent);
        st.acceptHouse(house);
        (address o, address p, address a) = _houseParties();
        assertEq(o, agent);
        assertEq(p, address(0));
        assertEq(a, newAgent);
    }

    function test_F10_pendingOwnerBecomingAgentBeforeAcceptingIsBlocked() public {
        vm.prank(owner);
        st.offerHouse(house, other);
        vm.prank(owner);
        st.setAgent(house, other); // owner appoints the pending owner as agent

        vm.prank(other);
        vm.expectRevert(ScaleTicket.RoleConflict.selector);
        st.acceptHouse(house);
        (address o, address p,) = _houseParties();
        assertEq(o, owner);
        assertEq(p, other);
    }

    function test_F10_ownerCanRetractOfferAfterBlockedAccept() public {
        vm.prank(owner);
        st.offerHouse(house, agent);
        vm.prank(agent);
        vm.expectRevert(ScaleTicket.RoleConflict.selector);
        st.acceptHouse(house);

        vm.prank(owner);
        st.offerHouse(house, other);
        vm.prank(agent);
        vm.expectRevert(ScaleTicket.NotPendingOwner.selector);
        st.acceptHouse(house);
        vm.prank(other);
        st.acceptHouse(house);
        (address o,,) = _houseParties();
        assertEq(o, other);
    }


    // ============================================================ F-12 (per-ticket confirmation round)

    bytes32 constant CONFIRM_TYPEHASH_EXPECTED = keccak256(
        "Confirm(uint256 ticketId,uint64 observedQuantity,address payee,bytes32 evidenceHash,uint256 round,uint256 deadline)"
    );

    /// Independent EIP-712 digest: does not call confirmDigest.
    function _manualDigest(uint256 id, uint64 observed, uint256 round, uint256 deadline) internal view returns (bytes32) {
        (,, address payee,,, bytes32 evidence,,,,,,) = st.tickets(id);
        bytes32 domainSep = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("ScaleTicket"),
                keccak256("1"),
                block.chainid,
                address(st)
            )
        );
        bytes32 structHash =
            keccak256(abi.encode(CONFIRM_TYPEHASH_EXPECTED, id, observed, payee, evidence, round, deadline));
        return keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
    }

    function _signDigest(bytes32 digest) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(witnessKey, digest);
        return abi.encodePacked(r, s, v);
    }

    /// Freeze via an on-chain zero reading (witness, no signature involved), then owner reopens.
    function _freezeAndReopen(uint256 id) internal {
        vm.prank(witness);
        st.confirm(id, 0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
        vm.prank(owner);
        st.reopen(id, bytes32(0));
    }

    function _submitSig(uint256 id, uint64 observed, uint256 deadline, bytes memory sig) internal {
        vm.prank(other);
        st.confirmBySig(id, observed, witness, deadline, sig);
    }

    function test_F12_typehashIncludesRound() public view {
        assertEq(st.CONFIRM_TYPEHASH(), CONFIRM_TYPEHASH_EXPECTED);
    }

    function test_F12_confirmRoundStartsZeroAndIncrementsByOnePerReopen() public {
        uint256 id = _cut(10_000, keccak256("f12-a"));
        uint256 untouched = _cut(10_000, keccak256("f12-a2"));
        assertEq(st.confirmRound(id), 0);

        for (uint256 i = 1; i <= 3; i++) {
            _freezeAndReopen(id);
            assertEq(st.confirmRound(id), i);
        }
        assertEq(st.confirmRound(untouched), 0, "rounds are per ticket");
        assertEq(st.confirmRound(9_999), 0);
    }

    function test_F12_failedReopenDoesNotBumpRound() public {
        uint256 id = _cut(10_000, keccak256("f12-b"));
        vm.prank(owner);
        vm.expectRevert(ScaleTicket.BadStatus.selector); // Open, not Frozen
        st.reopen(id, bytes32(0));
        assertEq(st.confirmRound(id), 0);

        _freezeAndReopen(id);
        vm.prank(other);
        vm.expectRevert(ScaleTicket.NotHouseOwner.selector);
        st.reopen(id, bytes32(0));
        assertEq(st.confirmRound(id), 1);
    }

    function test_F12_confirmingDoesNotBumpRound() public {
        uint256 id = _cut(10_000, keccak256("f12-c"));
        _submit(id, 10_000, block.timestamp + 1 hours);
        assertEq(st.confirmRound(id), 0);
        vm.prank(owner);
        st.voidTicket(id, bytes32(0));
        assertEq(st.confirmRound(id), 0);
    }

    function test_F12_ticketsGetterStillReturnsTwelveFields() public {
        uint256 id = _cut(10_000, keccak256("f12-d"));
        _freezeAndReopen(id);
        (
            uint256 houseId,
            address issuer,
            address payee,
            address wit,
            bytes32 rateId,
            bytes32 evidence,
            uint128 unitPrice,
            uint64 quantity,
            uint64 confirmedQuantity,
            uint64 cutAt,
            uint64 settledAt,
            ScaleTicket.Status status
        ) = st.tickets(id);
        assertEq(houseId, house);
        assertEq(issuer, clerk);
        assertEq(payee, supplier);
        assertEq(wit, address(0), "witness cleared by reopen");
        assertEq(rateId, RICE);
        assertEq(evidence, keccak256("f12-d"));
        assertEq(unitPrice, PRICE);
        assertEq(quantity, 10_000);
        assertEq(confirmedQuantity, 0);
        assertEq(cutAt, uint64(block.timestamp));
        assertEq(settledAt, 0);
        assertEq(uint8(status), uint8(ScaleTicket.Status.Open));
    }

    function test_F12_confirmDigestMatchesIndependentEip712AndIsWhatConfirmBySigVerifies() public {
        uint256 id = _cut(10_000, keccak256("f12-e"));
        uint256 deadline = block.timestamp + 1 hours;

        // round 0
        assertEq(st.confirmDigest(id, 10_000, deadline), _manualDigest(id, 10_000, 0, deadline));
        // round 1 and 2
        _freezeAndReopen(id);
        assertEq(st.confirmDigest(id, 10_000, deadline), _manualDigest(id, 10_000, 1, deadline));
        assertTrue(st.confirmDigest(id, 10_000, deadline) != _manualDigest(id, 10_000, 0, deadline));
        _freezeAndReopen(id);
        bytes32 d2 = _manualDigest(id, 10_000, 2, deadline);
        assertEq(st.confirmDigest(id, 10_000, deadline), d2);

        // sign the CONTRACT's digest and submit: accepted and burned
        bytes32 viaView = st.confirmDigest(id, 10_000, deadline);
        _submitSig(id, 10_000, deadline, _signDigest(viaView));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertTrue(st.usedConfirmDigest(d2));
    }

    function test_F12_independentlySignedDigestIsAccepted() public {
        uint256 id = _cut(10_000, keccak256("f12-f"));
        _freezeAndReopen(id); // round 1
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 d = _manualDigest(id, 10_000, 1, deadline); // never touches confirmDigest
        _submitSig(id, 10_000, deadline, _signDigest(d));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertTrue(st.usedConfirmDigest(d));
    }

    function test_F12_unsubmittedSignatureFromBeforeReopenRevertsBadSignature() public {
        uint256 id = _cut(10_000, keccak256("f12-g"));
        uint256 deadline = block.timestamp + 1 hours;
        // Witness signs an in-tolerance reading for round 0 but it is never submitted.
        (bytes memory oldSig, bytes32 oldDigest) = _sign(id, 10_000, deadline);

        // Meanwhile the ticket goes through freeze + reopen -> round 1.
        _freezeAndReopen(id);
        assertEq(st.confirmRound(id), 1);

        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 10_000, witness, deadline, oldSig);
        assertFalse(st.usedConfirmDigest(oldDigest), "old digest never burned");
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Open));

        // A fresh signature for the new round works (same reading, same deadline).
        (bytes memory newSig, bytes32 newDigest) = _sign(id, 10_000, deadline);
        assertTrue(newDigest != oldDigest);
        _submitSig(id, 10_000, deadline, newSig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertTrue(st.usedConfirmDigest(newDigest));
    }

    function test_F12_signatureForRoundNCannotBeUsedInRoundNPlus1EvenIfIdentical() public {
        uint256 id = _cut(10_000, keccak256("f12-h"));
        uint256 deadline = block.timestamp + 1 hours;

        // Round 0: a signed out-of-tolerance reading is submitted and freezes the ticket.
        (bytes memory sig0, bytes32 d0) = _sign(id, 9_000, deadline);
        _submitSig(id, 9_000, deadline, sig0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));
        vm.prank(owner);
        st.reopen(id, bytes32(0));

        // Round 1: identical ticket, quantity, evidence, payee and deadline. Old sig must not work.
        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 9_000, witness, deadline, sig0);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Open));

        // The identical reading signed afresh for round 1 is a different digest and is accepted.
        (bytes memory sig1, bytes32 d1) = _sign(id, 9_000, deadline);
        assertTrue(d0 != d1);
        _submitSig(id, 9_000, deadline, sig1);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Frozen));

        // And a round-1 signature does not work in round 2.
        vm.prank(owner);
        st.reopen(id, bytes32(0));
        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 9_000, witness, deadline, sig1);
    }

    function test_F12_signatureForFutureRoundOnlyValidAfterReopen() public {
        uint256 id = _cut(10_000, keccak256("f12-i"));
        _freezeAndReopen(id); // round 1; ticket Open
        _freezeAndReopen(id); // round 2; ticket Open
        uint256 deadline = block.timestamp + 1 hours;
        // pre-sign round 3 (does not exist yet)
        bytes memory sig3 = _signDigest(_manualDigest(id, 10_000, 3, deadline));

        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(id, 10_000, witness, deadline, sig3);

        _freezeAndReopen(id); // round 3
        _submitSig(id, 10_000, deadline, sig3);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
    }

    function test_F12_replayWithinSameRoundStillRevertsSignatureAlreadyUsed() public {
        uint256 id = _cut(10_000, keccak256("f12-j"));
        _freezeAndReopen(id); // round 1
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sig, bytes32 d) = _sign(id, 10_000, deadline);
        _submitSig(id, 10_000, deadline, sig);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertTrue(st.usedConfirmDigest(d));

        _expectReplay(id, 10_000, deadline, sig); // same round, ticket Confirmed
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
    }

    function test_F12_signatureIsBoundToTicket() public {
        uint256 a = _cut(10_000, keccak256("f12-k1"));
        uint256 b = _cut(10_000, keccak256("f12-k2"));
        uint256 deadline = block.timestamp + 1 hours;
        (bytes memory sigA,) = _sign(a, 10_000, deadline);
        vm.prank(other);
        vm.expectRevert(ScaleTicket.BadSignature.selector);
        st.confirmBySig(b, 10_000, witness, deadline, sigA);
    }

    function testFuzz_F12_digestChangesWithEveryRound(uint64 observed, uint256 deadline, uint8 reopens) public {
        reopens = uint8(bound(reopens, 1, 6));
        uint256 id = _cut(10_000, keccak256("f12-fuzz"));
        bytes32 prev = st.confirmDigest(id, observed, deadline);
        assertEq(prev, _manualDigest(id, observed, 0, deadline));
        for (uint256 i = 1; i <= reopens; i++) {
            _freezeAndReopen(id);
            assertEq(st.confirmRound(id), i);
            bytes32 cur = st.confirmDigest(id, observed, deadline);
            assertTrue(cur != prev, "digest repeats across rounds");
            assertEq(cur, _manualDigest(id, observed, i, deadline));
            prev = cur;
        }
    }

    // ============================================================ F-11 (accepted)

    function _confirmedTicket(bytes32 ev) internal returns (uint256 id) {
        id = _cut(10_000, ev);
        vm.prank(witness);
        st.confirm(id, 10_000);
    }

    function test_F11_agentLowersPayeeCapToZeroAndTicketRefusesOverPayeeCap() public {
        uint256 id = _confirmedTicket(keccak256("f11-a"));
        vm.expectEmit(true, true, true, true, address(st));
        emit ScaleTicket.PayeeCapSet(house, supplier, 0, agent, keccak256("risk"));
        vm.prank(agent);
        st.setPayeeCap(house, supplier, 0, keccak256("risk"));
        assertEq(st.effectivePayeeCap(house, supplier), 0);

        vm.prank(agent);
        (bool paid, ScaleTicket.Reason reason) = st.release(id, supplier, 20_000_000, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.OverPayeeCap));
        // refusal leaves the ticket untouched
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(usdc.balanceOf(supplier), 0);
    }

    function test_F11_agentCannotRaiseCapOnceLoweredToZero() public {
        vm.startPrank(agent);
        st.setPayeeCap(house, supplier, 0, bytes32(0));
        vm.expectRevert(ScaleTicket.CapNotLowered.selector);
        st.setPayeeCap(house, supplier, 1, bytes32(0));
        vm.expectRevert(ScaleTicket.CapNotLowered.selector);
        st.setPayeeCap(house, supplier, MAX_TICKET, bytes32(0));
        vm.stopPrank();
        assertEq(st.effectivePayeeCap(house, supplier), 0);
    }

    function test_F11_agentCannotRaiseAboveDefaultCap() public {
        vm.prank(agent);
        vm.expectRevert(ScaleTicket.CapNotLowered.selector);
        st.setPayeeCap(house, supplier, MAX_TICKET + 1, bytes32(0));
    }

    function test_F11_ownerRaisesCapAndTicketThenPays() public {
        uint256 id = _confirmedTicket(keccak256("f11-b"));
        vm.prank(agent);
        st.setPayeeCap(house, supplier, 0, bytes32(0));
        vm.prank(agent);
        st.release(id, supplier, 20_000_000, bytes32(0)); // refused OverPayeeCap

        vm.prank(owner);
        st.setPayeeCap(house, supplier, 20_000_000, keccak256("cleared"));

        vm.prank(agent);
        (bool paid, ScaleTicket.Reason reason) = st.release(id, supplier, 20_000_000, bytes32(0));
        assertTrue(paid);
        assertEq(uint8(reason), uint8(ScaleTicket.Reason.None));
        assertEq(usdc.balanceOf(supplier), 20_000_000);
    }

    function test_F11_strangerCannotSetPayeeCap() public {
        vm.prank(other);
        vm.expectRevert(ScaleTicket.NotAgent.selector);
        st.setPayeeCap(house, supplier, 0, bytes32(0));
    }

    // ============================================================ F-15 (token preflight can't revert release)

    uint8 constant M_NORMAL = 0;
    uint8 constant M_REVERT = 1;
    uint8 constant M_BURN = 2;
    uint8 constant M_GARBAGE = 3;

    function _hostile() internal returns (ReviewHostileUSDC t) {
        t = new ReviewHostileUSDC();
        _setUpHouse(IERC20(address(t))); // `house` now points at the hostile-token house
    }

    function _modes(ReviewHostileUSDC t, uint8 b, uint8 a, uint8 x) internal {
        t.setModes(ReviewHostileUSDC.Mode(b), ReviewHostileUSDC.Mode(a), ReviewHostileUSDC.Mode(x));
    }

    function _refusedTransferFailed(uint256 id, bytes32 why) internal {
        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.TransferFailed, why);
        (bool paid, ScaleTicket.Reason r) = _release(id, GROSS_10K, why);
        assertFalse(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
    }

    /// Restores a well-behaved token, then checks the failed release moved nothing and left no trace.
    function _assertUntouched(ReviewHostileUSDC t, uint256 id, uint256 ownerBefore, uint256 spentBefore) internal {
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed), "still Confirmed");
        assertEq(_settledAt(id), 0, "settledAt untouched");
        assertEq(st.spentToday(house), spentBefore, "spentToday unchanged");
        assertEq(t.balanceOf(owner), ownerBefore, "owner funds unmoved");
        assertEq(t.balanceOf(supplier), 0, "payee unpaid");
    }

    function _f15Refusal(uint8 b, uint8 a, bytes32 ev) internal {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(ev);
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, b, a, M_NORMAL);

        vm.recordLogs();
        _refusedTransferFailed(id, keccak256("why"));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fromSt;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(st)) {
                fromSt++;
                assertEq(logs[i].topics[0], ScaleTicket.ReleaseRefused.selector);
            }
            assertTrue(logs[i].emitter != address(t), "no token Transfer");
        }
        assertEq(fromSt, 1, "exactly one public refusal");
        _assertUntouched(t, id, ownerBefore, 0);
    }

    function test_F15_balanceOfRevertsGivesPublicTransferFailedRefusal() public {
        _f15Refusal(M_REVERT, M_NORMAL, keccak256("f15-bal"));
    }

    function test_F15_allowanceRevertsGivesPublicTransferFailedRefusal() public {
        _f15Refusal(M_NORMAL, M_REVERT, keccak256("f15-allow"));
    }

    function test_F15_balanceOfUndecodableReturnGivesTransferFailedRefusal() public {
        _f15Refusal(M_GARBAGE, M_NORMAL, keccak256("f15-bal-garbage"));
    }

    function test_F15_allowanceUndecodableReturnGivesTransferFailedRefusal() public {
        _f15Refusal(M_NORMAL, M_GARBAGE, keccak256("f15-allow-garbage"));
    }

    function test_F15_spentTodayUnchangedByRefusalAfterEarlierPayment() public {
        ReviewHostileUSDC t = _hostile();
        uint256 first = _confirmedTicket(keccak256("f15-first"));
        (bool paid,) = _release(first, GROSS_10K, bytes32(0));
        assertTrue(paid);
        uint256 second = _confirmedTicket(keccak256("f15-second"));
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, M_REVERT, M_NORMAL, M_NORMAL);
        _refusedTransferFailed(second, bytes32(0));
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        assertEq(st.spentToday(house), GROSS_10K, "only the paid ticket counts");
        assertEq(t.balanceOf(owner), ownerBefore);
        assertEq(uint8(_status(second)), uint8(ScaleTicket.Status.Confirmed));
    }

    function test_F15_ownerCanVoidTicketStuckBehindRevertingBalanceOf() public {
        ReviewHostileUSDC t = _hostile();
        bytes32 ev = keccak256("f15-void-bal");
        uint256 id = _confirmedTicket(ev);
        _modes(t, M_REVERT, M_NORMAL, M_NORMAL);
        _refusedTransferFailed(id, bytes32(0));

        vm.prank(owner);
        st.voidTicket(id, keccak256("token broken"));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Voided));
        assertEq(st.evidenceTicket(house, ev), 0, "evidence freed");
    }

    function test_F15_ownerCanVoidTicketStuckBehindRevertingAllowance() public {
        ReviewHostileUSDC t = _hostile();
        bytes32 ev = keccak256("f15-void-allow");
        uint256 id = _confirmedTicket(ev);
        _modes(t, M_NORMAL, M_REVERT, M_NORMAL);
        _refusedTransferFailed(id, bytes32(0));

        vm.prank(owner);
        st.voidTicket(id, keccak256("token broken"));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Voided));
        assertEq(st.evidenceTicket(house, ev), 0, "evidence freed");
    }

    function test_F15_sameTicketPaysOnceTokenRecovers() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f15-recover"));
        _modes(t, M_REVERT, M_REVERT, M_NORMAL);
        _refusedTransferFailed(id, bytes32(0));
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);

        (bool paid, ScaleTicket.Reason r) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.None));
        assertEq(t.balanceOf(supplier), GROSS_10K);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
    }

    function test_F15_normalTokenStillPaysWithAndWithoutLevy() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f15-pay-a"));
        (bool paid,) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(t.balanceOf(supplier), GROSS_10K);

        address levyRcpt = makeAddr("levyRcpt");
        _setLevy(500, levyRcpt);
        uint256 id2 = _confirmedTicket(keccak256("f15-pay-b"));
        (paid,) = _release(id2, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(t.balanceOf(levyRcpt), 1_000_000);
        assertEq(t.balanceOf(supplier), GROSS_10K + 19_000_000);
        assertEq(st.spentToday(house), 2 * GROSS_10K);
    }

    function test_F15_insufficientFloatShortBalanceUnchanged() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f15-short-bal"));
        uint256 surplus = t.balanceOf(owner) - (GROSS_10K - 1); // leave one base unit short
        vm.prank(owner);
        t.transfer(other, surplus);
        uint256 ownerBefore = t.balanceOf(owner);

        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.InsufficientFloat, bytes32(0));
        (bool paid, ScaleTicket.Reason r) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.InsufficientFloat));
        _assertUntouched(t, id, ownerBefore, 0);
    }

    function test_F15_insufficientFloatShortAllowanceUnchanged() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f15-short-allow"));
        vm.prank(owner);
        t.approve(address(st), GROSS_10K - 1);
        uint256 ownerBefore = t.balanceOf(owner);

        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.InsufficientFloat, bytes32(0));
        (bool paid, ScaleTicket.Reason r) = _release(id, GROSS_10K, bytes32(0));
        assertFalse(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.InsufficientFloat));
        _assertUntouched(t, id, ownerBefore, 0);
    }

    function test_F15_exactBalanceAndAllowancePays() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f15-exact"));
        vm.startPrank(owner);
        t.transfer(other, t.balanceOf(owner) - GROSS_10K);
        t.approve(address(st), GROSS_10K);
        vm.stopPrank();
        (bool paid,) = _release(id, GROSS_10K, bytes32(0));
        assertTrue(paid);
        assertEq(t.balanceOf(owner), 0);
    }

    function test_F15_floatCoversIsDirectlyCallableReadOnlyAndCorrect() public {
        ReviewHostileUSDC t = _hostile();
        IERC20 tok = IERC20(address(t));
        uint256 bal = t.balanceOf(owner);

        // callable via STATICCALL => it is genuinely read-only
        (bool ok, bytes memory ret) =
            address(st).staticcall(abi.encodeCall(st.floatCovers, (tok, owner, GROSS_10K)));
        assertTrue(ok);
        assertTrue(abi.decode(ret, (bool)));

        assertTrue(st.floatCovers(tok, owner, 0));
        assertTrue(st.floatCovers(tok, owner, bal)); // exact balance, allowance is max
        assertFalse(st.floatCovers(tok, owner, bal + 1)); // short balance
        assertFalse(st.floatCovers(tok, other, 1)); // no balance
        vm.prank(owner);
        t.approve(address(st), 100);
        assertTrue(st.floatCovers(tok, owner, 100)); // exact allowance
        assertFalse(st.floatCovers(tok, owner, 101)); // short allowance
    }

    function test_F15_floatCoversCalledDirectlyBubblesTokenRevert() public {
        ReviewHostileUSDC t = _hostile();
        _modes(t, M_REVERT, M_NORMAL, M_NORMAL);
        vm.expectRevert(bytes("hostile: balanceOf"));
        st.floatCovers(IERC20(address(t)), owner, 1);
        _modes(t, M_NORMAL, M_REVERT, M_NORMAL);
        vm.expectRevert(bytes("hostile: allowance"));
        st.floatCovers(IERC20(address(t)), owner, 1);
    }

    function testFuzz_F15_floatCoversMatchesBalanceAndAllowance(uint128 bal, uint128 allow, uint128 amt) public {
        ReviewUSDC t = new ReviewUSDC();
        address holder = makeAddr("holder");
        t.mint(holder, bal);
        vm.prank(holder);
        t.approve(address(st), allow);
        assertEq(st.floatCovers(IERC20(address(t)), holder, amt), bal >= amt && allow >= amt);
    }

    // ============================================================ F-17 (gas reserve around token calls)

    uint8 constant O_OOG = 0; // reverted with empty data (plain out-of-gas)
    uint8 constant O_PAID = 1;
    uint8 constant O_REFUSED = 2; // returned (false, reason) -- a public refusal
    uint8 constant O_INSUFFICIENT = 3; // reverted InsufficientGas()
    uint8 constant O_STARVED = 4; // reverted TokenCallOutOfGas()
    uint8 constant O_OTHER = 5;

    /// A "normal" caller gas limit: well above the cost of a healthy release, below the point
    /// where the 1/64 of gas a burning token cannot consume is itself ample.
    uint256 constant GAS_NORMAL = 1_000_000;

    function _tryRelease(uint256 id, uint256 g) internal returns (uint8 o, ScaleTicket.Reason r) {
        vm.prank(agent);
        try st.release{gas: g}(id, supplier, GROSS_10K, bytes32(0)) returns (bool p, ScaleTicket.Reason rs) {
            r = rs;
            o = p ? O_PAID : O_REFUSED;
        } catch (bytes memory e) {
            if (e.length == 0) o = O_OOG;
            else if (bytes4(e) == ScaleTicket.InsufficientGas.selector) o = O_INSUFFICIENT;
            else if (bytes4(e) == ScaleTicket.TokenCallOutOfGas.selector) o = O_STARVED;
            else o = O_OTHER;
        }
    }

    function _isGasRevert(uint8 o) internal pure returns (bool) {
        return o == O_OOG || o == O_INSUFFICIENT || o == O_STARVED;
    }

    /// Release at `g` gas must revert TokenCallOutOfGas, emit nothing from the ticket contract
    /// and leave everything untouched.
    function _assertBurnReverts(ReviewHostileUSDC t, uint256 id, uint256 g, address levyRcpt) internal {
        uint256 ownerBefore = t.balanceOf(owner);
        vm.recordLogs();
        (uint8 o,) = _tryRelease(id, g);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(o, O_STARVED, "reverts TokenCallOutOfGas, not a refusal");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(st), "no false refusal / release event");
        }
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed), "still Confirmed");
        assertEq(_settledAt(id), 0);
        assertEq(st.spentToday(house), 0);
        assertEq(t.balanceOf(owner), ownerBefore, "owner unmoved");
        assertEq(t.balanceOf(supplier), 0);
        if (levyRcpt != address(0)) assertEq(t.balanceOf(levyRcpt), 0);
        // the burning was only a transient token fault: with a healthy token the same ticket pays
        (uint8 o2,) = _tryRelease(id, GAS_NORMAL);
        assertEq(o2, O_PAID, "ticket still releasable");
    }

    function test_F17_constantsMatchSpec() public view {
        assertEq(st.TOKEN_CALL_GAS_RESERVE(), 80_000);
        assertEq(st.TOKEN_CALL_GAS_SLACK(), 20_000);
    }

    // ---- (a) gas-burning token

    function test_F17_burnAllGasInPayoutLegRevertsTokenCallOutOfGas() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f17-a-pay"));
        _modes(t, M_NORMAL, M_NORMAL, M_BURN);
        _assertBurnReverts(t, id, GAS_NORMAL, address(0));
    }

    function test_F17_burnAllGasInLevyLegRevertsTokenCallOutOfGasAndPayeeLegRolledBack() public {
        ReviewHostileUSDC t = _hostile();
        address levyRcpt = makeAddr("levyRcpt");
        _setLevy(500, levyRcpt);
        t.setXferTarget(levyRcpt); // payee leg succeeds, only the levy leg burns all gas
        uint256 id = _confirmedTicket(keccak256("f17-a-levy"));
        _modes(t, M_NORMAL, M_NORMAL, M_BURN);
        _assertBurnReverts(t, id, GAS_NORMAL, levyRcpt);
    }

    function test_F17_burnAllGasInBalanceOfPreflightRevertsTokenCallOutOfGas() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f17-a-bal"));
        _modes(t, M_BURN, M_NORMAL, M_NORMAL);
        // owner's balance cannot be read while burning, so read it from the normal state first
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, M_BURN, M_NORMAL, M_NORMAL);
        vm.recordLogs();
        (uint8 o,) = _tryRelease(id, GAS_NORMAL);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(o, O_STARVED);
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(st));
        }
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(st.spentToday(house), 0);
        assertEq(t.balanceOf(owner), ownerBefore);
        (uint8 o2,) = _tryRelease(id, GAS_NORMAL);
        assertEq(o2, O_PAID);
    }

    function test_F17_burnAllGasInAllowancePreflightRevertsTokenCallOutOfGas() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f17-a-allow"));
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, M_NORMAL, M_BURN, M_NORMAL);
        vm.recordLogs();
        (uint8 o,) = _tryRelease(id, GAS_NORMAL);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(o, O_STARVED);
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(st));
        }
        _modes(t, M_NORMAL, M_NORMAL, M_NORMAL);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
        assertEq(st.spentToday(house), 0);
        assertEq(t.balanceOf(owner), ownerBefore);
        (uint8 o2,) = _tryRelease(id, GAS_NORMAL);
        assertEq(o2, O_PAID);
    }

    function test_F17_burnAtSeveralNormalGasLimitsAlwaysRevertsNeverRefuses() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f17-a-several"));
        uint256[5] memory gs = [uint256(200_000), 300_000, 500_000, 800_000, 1_000_000];
        for (uint256 m = 0; m < 3; m++) {
            for (uint256 i = 0; i < gs.length; i++) {
                uint256 snap = vm.snapshotState();
                if (m == 0) _modes(t, M_NORMAL, M_NORMAL, M_BURN);
                if (m == 1) _modes(t, M_BURN, M_NORMAL, M_NORMAL);
                if (m == 2) _modes(t, M_NORMAL, M_BURN, M_NORMAL);
                (uint8 o,) = _tryRelease(id, gs[i]);
                assertEq(o, O_STARVED, "burning token => TokenCallOutOfGas");
                vm.revertToState(snap);
            }
        }
    }

    // legs of a token call: which one misbehaves
    uint8 constant LEG_PAYEE = 0;
    uint8 constant LEG_BALANCE = 1;
    uint8 constant LEG_ALLOWANCE = 2;
    uint8 constant LEG_LEVY = 3;

    /// Hostile-token house whose `leg` misbehaves with `mode` (the modes are armed here, so
    /// balances must be read BEFORE calling this). The levy leg uses a house with levyBps > 0
    /// and breaks only transfers to the levy recipient, so the payee leg succeeds first.
    function _brokenLeg(uint8 leg, uint8 mode, bytes32 ev)
        internal
        returns (ReviewHostileUSDC t, uint256 id, address levyRcpt, uint256 ownerBefore)
    {
        t = _hostile();
        if (leg == LEG_LEVY) {
            levyRcpt = makeAddr("levyRcpt");
            _setLevy(500, levyRcpt);
            t.setXferTarget(levyRcpt);
        }
        id = _confirmedTicket(ev);
        ownerBefore = t.balanceOf(owner);
        _modes(
            t,
            leg == LEG_BALANCE ? mode : M_NORMAL,
            leg == LEG_ALLOWANCE ? mode : M_NORMAL,
            (leg == LEG_PAYEE || leg == LEG_LEVY) ? mode : M_NORMAL
        );
    }

    /// With the token burning all its gas on `leg`, release at gas `g` must revert
    /// TokenCallOutOfGas and emit nothing from the ticket contract. State is checked after
    /// the token is made healthy again by the caller (see `_assertUntouched`).
    function _expectStarvedAt(uint256 id, uint256 g, string memory what) internal {
        vm.recordLogs();
        (uint8 o,) = _tryRelease(id, g);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(o, O_STARVED, what);
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(st), "no refusal / release event from the ticket");
        }
    }

    /// F-17 hardening: the starvation threshold scales with the gas budget, so a token that burns
    /// all its gas is detected at multi-million gas limits too. It must never be turned into a
    /// public TransferFailed refusal (the earlier false refusal began around 1.4M-2M gas).
    function test_F17_burnWithVeryLargeGasLimitStillRevertsTokenCallOutOfGas() public {
        uint256[6] memory gs =
            [uint256(1_400_000), 2_000_000, 3_000_000, 5_000_000, 10_000_000, 30_000_000];
        for (uint8 leg = 0; leg < 4; leg++) {
            (ReviewHostileUSDC t, uint256 id, address levyRcpt, uint256 ownerBefore) =
                _brokenLeg(leg, M_BURN, keccak256(abi.encode("f17-a-huge", leg)));
            for (uint256 i = 0; i < gs.length; i++) {
                _expectStarvedAt(id, gs[i], "burn-all-gas => TokenCallOutOfGas at a huge limit");
            }
            _assertUntouched(t, id, ownerBefore, 0);
            if (levyRcpt != address(0)) assertEq(t.balanceOf(levyRcpt), 0, "levy recipient unpaid");
            // the fault was transient: with a healthy token the same ticket pays
            (uint8 o2,) = _tryRelease(id, GAS_NORMAL);
            assertEq(o2, O_PAID, "ticket still releasable once the token is healthy");
        }
    }

    /// A 1,000,000,000 gas limit burns almost the whole per-test gas budget, so each leg gets its
    /// own test and there is no follow-up payment inside it (only the untouched-state checks).
    function _burnAt1B(uint8 leg) internal {
        (ReviewHostileUSDC t, uint256 id, address levyRcpt, uint256 ownerBefore) =
            _brokenLeg(leg, M_BURN, keccak256(abi.encode("f17-a-1b", leg)));
        _expectStarvedAt(id, 1_000_000_000, "burn-all-gas => TokenCallOutOfGas at 1B gas");
        _assertUntouched(t, id, ownerBefore, 0);
        assertEq(t.balanceOf(levyRcpt), 0, "levy recipient unpaid");
    }

    function test_F17_burnAt1BGasInBalanceOfLegStillRevertsTokenCallOutOfGas() public {
        _burnAt1B(LEG_BALANCE);
    }

    function test_F17_burnAt1BGasInAllowanceLegStillRevertsTokenCallOutOfGas() public {
        _burnAt1B(LEG_ALLOWANCE);
    }

    function test_F17_burnAt1BGasInPayeeLegStillRevertsTokenCallOutOfGas() public {
        _burnAt1B(LEG_PAYEE);
    }

    function test_F17_burnAt1BGasInLevyLegStillRevertsTokenCallOutOfGas() public {
        _burnAt1B(LEG_LEVY);
    }

    // ---- (b) caller-gas boundary on a healthy token

    function test_F17_belowReservePlusSlackRevertsInsufficientGas() public {
        uint256 id = _confirmedTicket(keccak256("f17-b-insuff"));
        (uint8 o,) = _tryRelease(id, 99_000);
        assertEq(o, O_INSUFFICIENT, "reverts InsufficientGas");
    }

    function test_F17_lowCallerGasNeverFalselyRefusesHealthyTokenAndLeavesTicketUntouched() public {
        uint256 id = _confirmedTicket(keccak256("f17-b-low"));
        uint256[6] memory gs = [uint256(30_000), 50_000, 99_000, 120_000, 150_000, 180_000];
        uint256 ownerBefore = usdc.balanceOf(owner);
        for (uint256 i = 0; i < gs.length; i++) {
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            (uint8 o,) = _tryRelease(id, gs[i]);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertTrue(o != O_REFUSED, "never a (false, TransferFailed) for a healthy token");
            if (_isGasRevert(o)) {
                for (uint256 j = 0; j < logs.length; j++) {
                    assertTrue(logs[j].emitter != address(st), "no event from a gas-starved revert");
                }
                assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed), "ticket untouched");
                assertEq(_settledAt(id), 0);
                assertEq(st.spentToday(house), 0);
                assertEq(usdc.balanceOf(owner), ownerBefore);
                assertEq(usdc.balanceOf(supplier), 0);
            } else {
                assertEq(o, O_PAID);
            }
            vm.revertToState(snap);
        }
        // 50k, 99k and 120k are below the cost of a healthy release plus the gas reserve
        (uint8 o50,) = _tryRelease(id, 50_000);
        (uint8 o99,) = _tryRelease(id, 99_000);
        (uint8 o120,) = _tryRelease(id, 120_000);
        assertTrue(_isGasRevert(o50) && _isGasRevert(o99) && _isGasRevert(o120));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
    }

    /// Returns the smallest gas limit (searched at 1-gas resolution) at which a healthy release
    /// pays, after asserting no limit in the sweep ever yields a false refusal and that success
    /// is monotone (once it pays, every larger limit pays).
    function _sweepMinGas(uint256 id) internal returns (uint256 minGas) {
        uint256 coarse;
        for (uint256 g = 50_000; g <= 600_000; g += 1_000) {
            uint256 snap = vm.snapshotState();
            (uint8 o,) = _tryRelease(id, g);
            vm.revertToState(snap);
            assertTrue(o != O_REFUSED, "no false refusal in coarse sweep");
            if (o == O_PAID) {
                if (coarse == 0) coarse = g;
            } else {
                assertEq(coarse, 0, "monotone: once paying, always paying");
                assertTrue(_isGasRevert(o));
            }
        }
        assertGt(coarse, 0, "a healthy release succeeds within 600k gas");
        for (uint256 g = coarse - 1_000; g <= coarse; g++) {
            uint256 snap = vm.snapshotState();
            (uint8 o,) = _tryRelease(id, g);
            vm.revertToState(snap);
            assertTrue(o != O_REFUSED, "no false refusal in fine sweep");
            if (o == O_PAID) return g;
        }
        revert("unreachable");
    }

    function test_F17_sweepFindsMinimumGasForHealthyReleaseAndPaysAboveIt() public {
        uint256 id = _confirmedTicket(keccak256("f17-b-sweep"));
        uint256 minGas = _sweepMinGas(id);
        emit log_named_uint("F17 min gas limit for healthy release (no levy)", minGas);
        assertGt(minGas, st.TOKEN_CALL_GAS_RESERVE() + st.TOKEN_CALL_GAS_SLACK(), "needs more than reserve+slack");
        (uint8 below,) = _tryRelease(id, minGas - 1);
        assertTrue(_isGasRevert(below), "one gas below the minimum reverts");
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));

        (uint8 at, ScaleTicket.Reason r) = _tryRelease(id, minGas + 50_000);
        assertEq(at, O_PAID);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.None));
        assertEq(usdc.balanceOf(supplier), GROSS_10K);
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
    }

    function test_F17_sweepWithLevyFindsMinimumGas() public {
        _setLevy(500, makeAddr("levyRcpt"));
        uint256 id = _confirmedTicket(keccak256("f17-b-sweep-levy"));
        uint256 minGas = _sweepMinGas(id);
        emit log_named_uint("F17 min gas limit for healthy release (with levy)", minGas);
        assertGt(minGas, st.TOKEN_CALL_GAS_RESERVE() + st.TOKEN_CALL_GAS_SLACK());
        (uint8 at,) = _tryRelease(id, minGas + 50_000);
        assertEq(at, O_PAID);
        assertEq(usdc.balanceOf(supplier), 19_000_000);
    }

    function test_F17_healthyReleasePaysAtGenerousGasLimits() public {
        uint256[4] memory gs = [uint256(500_000), 1_000_000, 10_000_000, 100_000_000];
        for (uint256 i = 0; i < gs.length; i++) {
            uint256 id = _confirmedTicket(keccak256(abi.encode("f17-b-generous", i)));
            (uint8 o, ScaleTicket.Reason r) = _tryRelease(id, gs[i]);
            assertEq(o, O_PAID, "healthy token pays");
            assertEq(uint8(r), uint8(ScaleTicket.Reason.None));
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
        }
        assertEq(usdc.balanceOf(supplier), 4 * GROSS_10K);
    }

    // ---- (c) cheap revert in transferFrom is still a public TransferFailed refusal

    function test_F17_cheapTransferFromRevertOnPayeeLegStillRefusesAtNormalGas() public {
        ReviewHostileUSDC t = _hostile();
        uint256 id = _confirmedTicket(keccak256("f17-c-pay"));
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, M_NORMAL, M_NORMAL, M_REVERT);
        uint256[4] memory gs = [uint256(250_000), 500_000, GAS_NORMAL, 20_000_000];
        for (uint256 i = 0; i < gs.length; i++) {
            (uint8 o, ScaleTicket.Reason r) = _tryRelease(id, gs[i]);
            assertEq(o, O_REFUSED, "refusal, not a revert");
            assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
        }
        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.TransferFailed, bytes32(0));
        _release(id, GROSS_10K, bytes32(0));
        _assertUntouched(t, id, ownerBefore, 0);
    }

    function test_F17_cheapTransferFromRevertOnLevyLegStillRefusesAndRollsBackPayeeLeg() public {
        ReviewHostileUSDC t = _hostile();
        address levyRcpt = makeAddr("levyRcpt");
        _setLevy(500, levyRcpt);
        t.setXferTarget(levyRcpt);
        uint256 id = _confirmedTicket(keccak256("f17-c-levy"));
        uint256 ownerBefore = t.balanceOf(owner);
        _modes(t, M_NORMAL, M_NORMAL, M_REVERT);
        uint256[3] memory gs = [uint256(300_000), GAS_NORMAL, 20_000_000];
        for (uint256 i = 0; i < gs.length; i++) {
            (uint8 o, ScaleTicket.Reason r) = _tryRelease(id, gs[i]);
            assertEq(o, O_REFUSED);
            assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
        }
        vm.expectEmit(true, true, false, true, address(st));
        emit ScaleTicket.ReleaseRefused(id, house, ScaleTicket.Reason.TransferFailed, bytes32(0));
        _release(id, GROSS_10K, bytes32(0));
        _assertUntouched(t, id, ownerBefore, 0);
        assertEq(t.balanceOf(levyRcpt), 0);
    }

    /// Cheap revert on any leg stays a public TransferFailed refusal at normal AND very large
    /// gas limits (250k up to 1B): nothing moves and the ticket stays Confirmed.
    function _assertCheapRevertRefusesAtAllLimits(uint8 leg) internal {
        (ReviewHostileUSDC t, uint256 id, address levyRcpt, uint256 ownerBefore) =
            _brokenLeg(leg, M_REVERT, keccak256(abi.encode("f17-c-large", leg)));
        uint256[9] memory gs = [
            uint256(250_000), 500_000, GAS_NORMAL, 1_400_000, 3_000_000, 10_000_000, 30_000_000, 50_000_000,
            1_000_000_000
        ];
        for (uint256 i = 0; i < gs.length; i++) {
            (uint8 o, ScaleTicket.Reason r) = _tryRelease(id, gs[i]);
            assertEq(o, O_REFUSED, "cheap revert => public refusal, not a revert");
            assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
            assertEq(st.spentToday(house), 0);
        }
        _assertUntouched(t, id, ownerBefore, 0);
        assertEq(t.balanceOf(levyRcpt), 0, "no partial payment to the levy recipient");
    }

    function test_F17_cheapRevertInBalanceOfStillRefusesAtEveryGasLimitUpTo1B() public {
        _assertCheapRevertRefusesAtAllLimits(LEG_BALANCE);
    }

    function test_F17_cheapRevertInAllowanceStillRefusesAtEveryGasLimitUpTo1B() public {
        _assertCheapRevertRefusesAtAllLimits(LEG_ALLOWANCE);
    }

    function test_F17_cheapRevertInPayeeTransferStillRefusesAtEveryGasLimitUpTo1B() public {
        _assertCheapRevertRefusesAtAllLimits(LEG_PAYEE);
    }

    function test_F17_cheapRevertInLevyTransferStillRefusesAtEveryGasLimitUpTo1B() public {
        _assertCheapRevertRefusesAtAllLimits(LEG_LEVY);
    }

    // ---- (c2) moderate-gas clean revert: a genuine slow failure, not starvation

    function _outcomeName(uint8 o) internal pure returns (string memory) {
        if (o == O_PAID) return "PAID";
        if (o == O_REFUSED) return "REFUSED(TransferFailed)";
        if (o == O_INSUFFICIENT) return "REVERT InsufficientGas";
        if (o == O_STARVED) return "REVERT TokenCallOutOfGas";
        if (o == O_OOG) return "REVERT empty (OOG)";
        return "REVERT other";
    }

    /// Token burns ~300k gas then reverts cleanly on `slowLeg` (1 balanceOf, 2 allowance,
    /// 3 transferFrom). With ample gas this is a public TransferFailed refusal; at low limits it
    /// may be reported as starved (a revert), which is acceptable. Never paid, never partial.
    function _slowFailAt(uint8 slowLeg, uint256 id, ReviewSlowFailUSDC t, uint256 ownerBefore)
        internal
    {
        uint256[5] memory gs = [uint256(400_000), 600_000, 1_000_000, 3_000_000, 10_000_000];
        for (uint256 i = 0; i < gs.length; i++) {
            (uint8 o, ScaleTicket.Reason r) = _tryRelease(id, gs[i]);
            emit log_named_string(
                string.concat("F17 slow-fail(300k) leg ", vm.toString(slowLeg), " @ gas ", vm.toString(gs[i])),
                _outcomeName(o)
            );
            assertTrue(o == O_REFUSED || _isGasRevert(o), "refusal or gas revert only");
            if (o == O_REFUSED) assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
            if (gs[i] >= 3_000_000) {
                assertEq(o, O_REFUSED, "genuine slow failure with ample gas => public refusal");
                assertEq(uint8(r), uint8(ScaleTicket.Reason.TransferFailed));
            }
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
            assertEq(st.spentToday(house), 0);
        }
        t.setSlow(0, 300_000);
        assertEq(t.balanceOf(owner), ownerBefore, "owner funds unmoved");
        assertEq(t.balanceOf(supplier), 0, "payee unpaid");
    }

    function _slowToken(uint8 slowLeg, bytes32 ev)
        internal
        returns (ReviewSlowFailUSDC t, uint256 id, uint256 ownerBefore)
    {
        t = new ReviewSlowFailUSDC();
        _setUpHouse(IERC20(address(t)));
        id = _confirmedTicket(ev);
        ownerBefore = t.balanceOf(owner);
        t.setSlow(slowLeg, 300_000);
    }

    function test_F17_slowCleanRevertInPayeeTransferIsPublicRefusalAt3M() public {
        (ReviewSlowFailUSDC t, uint256 id, uint256 ownerBefore) = _slowToken(3, keccak256("f17-slow-pay"));
        _slowFailAt(3, id, t, ownerBefore);
        (uint8 o2,) = _tryRelease(id, GAS_NORMAL);
        assertEq(o2, O_PAID, "pays once the token stops failing");
    }

    function test_F17_slowCleanRevertInBalanceOfIsPublicRefusalAt3M() public {
        (ReviewSlowFailUSDC t, uint256 id, uint256 ownerBefore) = _slowToken(1, keccak256("f17-slow-bal"));
        _slowFailAt(1, id, t, ownerBefore);
    }

    function test_F17_slowCleanRevertInAllowanceIsPublicRefusalAt3M() public {
        (ReviewSlowFailUSDC t, uint256 id, uint256 ownerBefore) = _slowToken(2, keccak256("f17-slow-allow"));
        _slowFailAt(2, id, t, ownerBefore);
    }

    // ---- (d) fuzz the caller gas limit

    function testFuzz_F17_healthyTokenAtAnyGasLimitRevertsOrPaysNeverRefuses(uint256 g, bool withLevy) public {
        g = bound(g, 20_000, 50_000_000);
        if (withLevy) _setLevy(500, makeAddr("levyRcpt"));
        uint256 id = _confirmedTicket(keccak256("f17-d"));
        uint256 ownerBefore = usdc.balanceOf(owner);
        (uint8 o,) = _tryRelease(id, g);
        assertTrue(o != O_REFUSED, "never a TransferFailed refusal for a healthy token");
        assertTrue(o == O_PAID || _isGasRevert(o), "pays or gas-reverts");
        if (o == O_PAID) {
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid));
            assertEq(usdc.balanceOf(owner), ownerBefore - GROSS_10K);
            assertEq(st.spentToday(house), GROSS_10K);
        } else {
            assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Confirmed));
            assertEq(usdc.balanceOf(owner), ownerBefore);
            assertEq(st.spentToday(house), 0);
        }
    }

    /// For a token that burns all its gas on any of the four legs (balanceOf, allowance, payee
    /// transferFrom, levy transferFrom), at ANY caller gas limit from 200k to 50M the outcome is
    /// a revert: never a TransferFailed refusal and never a payout.
    function testFuzz_F17_burningTokenNeverPaysAtAnyGasLimit(uint256 g, uint8 leg) public {
        g = bound(g, 200_000, 50_000_000);
        leg = leg % 4;
        (ReviewHostileUSDC t, uint256 id, address levyRcpt, uint256 ownerBefore) =
            _brokenLeg(leg, M_BURN, keccak256("f17-d-burn"));
        (uint8 o,) = _tryRelease(id, g);
        assertTrue(o != O_PAID, "a burning token never pays");
        assertTrue(o != O_REFUSED, "a burning token never yields a TransferFailed refusal");
        assertEq(o, O_STARVED, "always a TokenCallOutOfGas revert");
        _assertUntouched(t, id, ownerBefore, 0);
        if (levyRcpt != address(0)) assertEq(t.balanceOf(levyRcpt), 0);
    }

    // ============================================================ F-14 (accepted risk: fee-on-transfer unsupported)

    /// Characterization of current, documented behaviour: a fee-on-transfer token delivers less
    /// than the amount, yet the transfer call succeeds, so the ticket is recorded as Paid for the
    /// FULL gross and the daily cap is consumed by the full gross. Such tokens are unsupported
    /// (see the @dev on `createHouse`).
    function test_F14_feeOnTransferTokenStillMarksTicketPaidForFullGross() public {
        ReviewHostileUSDC t = _hostile();
        t.setFeeBps(100); // 1% fee burned from the recipient's receipt
        uint256 id = _confirmedTicket(keccak256("f14"));
        uint256 ownerBefore = t.balanceOf(owner);

        vm.expectEmit(true, true, true, true, address(st));
        emit ScaleTicket.TicketReleased(id, house, supplier, GROSS_10K, 0, bytes32(0));
        (bool paid, ScaleTicket.Reason r) = _release(id, GROSS_10K, bytes32(0));

        assertTrue(paid);
        assertEq(uint8(r), uint8(ScaleTicket.Reason.None));
        assertEq(uint8(_status(id)), uint8(ScaleTicket.Status.Paid), "Paid for full gross");
        assertEq(st.spentToday(house), GROSS_10K, "daily spend counts the full gross");
        assertEq(t.balanceOf(owner), ownerBefore - GROSS_10K, "owner is debited the full gross");
        assertEq(t.balanceOf(supplier), GROSS_10K - GROSS_10K / 100, "payee actually received 1% less");
    }

    // ============================================================ F-16 (accepted risk: owner may self-appoint as agent)

    function test_F16_ownerCanAppointSelfAsAgentAndNewOwnerCanDoTheSame() public {
        // the house owner holds neither the issuer nor the witness role
        assertEq(st.roles(house, owner), 0);
        assertEq(st.roles(house, other), 0);

        vm.expectEmit(true, true, false, false, address(st));
        emit ScaleTicket.AgentSet(house, owner);
        vm.prank(owner);
        st.setAgent(house, owner);
        (, , address a,,,,,,,) = st.houses(house);
        assertEq(a, owner, "owner is now the agent");

        // ...and can act as the agent (release the ticket it owes)
        uint256 id = _confirmedTicket(keccak256("f16"));
        vm.prank(owner);
        (bool paid,) = st.release(id, supplier, GROSS_10K, bytes32(0));
        assertTrue(paid);

        // ownership moves to a new owner; the old owner stays on as agent
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        st.offerHouse(house, newOwner);
        vm.prank(newOwner);
        st.acceptHouse(house);
        (address o,, address a2,,,,,,,) = st.houses(house);
        assertEq(o, newOwner);
        assertEq(a2, owner, "previous owner still appointed as agent");

        // the new owner can in turn appoint themselves
        vm.prank(newOwner);
        st.setAgent(house, newOwner);
        (,, address a3,,,,,,,) = st.houses(house);
        assertEq(a3, newOwner, "new owner is now the agent");

        // the former owner no longer controls the agent seat
        vm.prank(owner);
        vm.expectRevert(ScaleTicket.NotHouseOwner.selector);
        st.setAgent(house, owner);
    }
}
