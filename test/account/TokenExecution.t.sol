// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

abstract contract BalanceTokenHarness {
    error InsufficientBalance(address account, uint256 balance, uint256 amount);

    mapping(address => uint256) public balanceOf;
    uint256 public transferCount;

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
    }

    function _move(address recipient, uint256 amount) internal {
        uint256 balance = balanceOf[msg.sender];
        if (balance < amount) {
            revert InsufficientBalance(msg.sender, balance, amount);
        }

        balanceOf[msg.sender] = balance - amount;
        balanceOf[recipient] += amount;
        transferCount++;
    }
}

contract TrueReturnTokenHarness is BalanceTokenHarness {
    function transfer(address recipient, uint256 amount) external returns (bool) {
        _move(recipient, amount);
        return true;
    }
}

contract NoReturnTokenHarness is BalanceTokenHarness {
    function transfer(address recipient, uint256 amount) external {
        _move(recipient, amount);
    }
}

contract FalseReturnTokenHarness is BalanceTokenHarness {
    function transfer(address recipient, uint256 amount) external returns (bool) {
        _move(recipient, amount);
        return false;
    }
}

contract RevertingTokenHarness {
    error TransferRejected();

    uint256 public transferAttempts;

    function transfer(address, uint256) external returns (bool) {
        transferAttempts++;
        revert TransferRejected();
    }
}

contract CallbackTokenHarness is BalanceTokenHarness {
    address public callbackAccount;
    bytes public callbackData;
    bool public callbackAttempted;
    bool public callbackSucceeded;
    bytes public callbackResult;

    function configureCallback(address account, bytes calldata data) external {
        callbackAccount = account;
        callbackData = data;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        _move(recipient, amount);

        if (!callbackAttempted && callbackAccount != address(0)) {
            callbackAttempted = true;
            (callbackSucceeded, callbackResult) = callbackAccount.call(callbackData);
        }

        return true;
    }
}

contract TokenExecutionTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    Vm.Wallet private authority;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authority = vm.createWallet("token-execution-authority");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);
        vm.deal(authority.addr, 10 ether);
    }

    function test_NativeETHTransferUsesSignedRecipientAndAmount() public {
        address recipient = address(0xBEEF);
        uint256 amount = 0.4 ether;

        bytes memory returnData = _execute(recipient, amount, bytes(""), 0);

        assertEq(returnData.length, 0);
        assertEq(authority.addr.balance, 10 ether - amount);
        assertEq(recipient.balance, amount);
        assertEq(_readNonce(), 1);
    }

    function test_NativeETHInsufficientBalanceRollsBackNonceAndTransfer() public {
        address recipient = address(0xBEEF);
        uint256 amount = 0.4 ether;
        vm.deal(authority.addr, amount - 1);
        bytes memory executionCall = _signedExecutionCall(recipient, amount, bytes(""), 0);

        vm.expectRevert();
        _call(authority.addr, executionCall);

        assertEq(authority.addr.balance, amount - 1);
        assertEq(recipient.balance, 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferAcceptsTrueReturn() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 125;
        token.mint(authority.addr, amount);

        bytes memory returnData = _execute(address(token), 0, _transferData(recipient, amount), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(token.balanceOf(recipient), amount);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20TransferAcceptsNoReturnData() public {
        NoReturnTokenHarness token = new NoReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 75;
        token.mint(authority.addr, amount);

        bytes memory returnData = _execute(address(token), 0, _transferData(recipient, amount), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(token.balanceOf(recipient), amount);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20FalseReturnRevertsAndRollsBackTokenStateAndNonce() public {
        FalseReturnTokenHarness token = new FalseReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 50;
        token.mint(authority.addr, amount);
        bytes memory executionCall = _signedExecutionCall(address(token), 0, _transferData(recipient, amount), 0);

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token)));
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.transferCount(), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20RevertBubblesAndRollsBackNonce() public {
        RevertingTokenHarness token = new RevertingTokenHarness();
        bytes memory data = _transferData(address(0xBEEF), 50);
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(RevertingTokenHarness.TransferRejected.selector);
        _call(authority.addr, executionCall);

        assertEq(token.transferAttempts(), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20InsufficientBalanceRevertsAndPreservesNonce() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        uint256 amount = 20;
        bytes memory executionCall = _signedExecutionCall(address(token), 0, _transferData(address(0xBEEF), amount), 0);

        vm.expectRevert(
            abi.encodeWithSelector(BalanceTokenHarness.InsufficientBalance.selector, authority.addr, 0, amount)
        );
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(address(0xBEEF)), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferReplayFailsWithoutSecondTransfer() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 60;
        token.mint(authority.addr, amount * 2);
        bytes memory executionCall = _signedExecutionCall(address(token), 0, _transferData(recipient, amount), 0);

        _call(authority.addr, executionCall);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.transferCount(), 1);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20TransferRejectsUnauthorizedSigner() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 30;
        token.mint(authority.addr, amount);
        Vm.Wallet memory unauthorized = vm.createWallet("unauthorized-token-signer");
        bytes memory data = _transferData(recipient, amount);
        bytes memory signature = _sign(unauthorized.privateKey, _authorizationDigest(address(token), 0, data, 0));

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(authority.addr, _executionCall(address(token), 0, data, 0, signature));

        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferBindsTokenRecipientAndAmount() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        TrueReturnTokenHarness otherToken = new TrueReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 15;
        token.mint(authority.addr, amount);
        bytes memory signedData = _transferData(recipient, amount);
        bytes memory signature = _sign(authority.privateKey, _authorizationDigest(address(token), 0, signedData, 0));

        vm.expectRevert();
        _call(authority.addr, _executionCall(address(token), 0, _transferData(address(0xCAFE), amount), 0, signature));
        vm.expectRevert();
        _call(authority.addr, _executionCall(address(token), 0, _transferData(recipient, amount + 1), 0, signature));
        vm.expectRevert();
        _call(authority.addr, _executionCall(address(otherToken), 0, signedData, 0, signature));

        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(otherToken.balanceOf(recipient), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferRequiresCanonicalCalldataAndZeroETHValue() public {
        TrueReturnTokenHarness token = new TrueReturnTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 10;
        token.mint(authority.addr, amount);
        bytes memory data = _transferData(recipient, amount);
        bytes memory valueCall = _signedExecutionCall(address(token), 1, data, 0);
        bytes memory malformedCall = _signedExecutionCall(address(token), 0, abi.encodePacked(data, hex"00"), 0);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ERC20TransferCannotSendETH.selector, 1));
        _call(authority.addr, valueCall);

        vm.expectRevert(VerbExecutor.InvalidERC20TransferCalldata.selector);
        _call(authority.addr, malformedCall);

        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20CallbackCannotReplayTheCurrentAuthorization() public {
        CallbackTokenHarness token = new CallbackTokenHarness();
        address recipient = address(0xBEEF);
        uint256 amount = 25;
        token.mint(authority.addr, amount);
        bytes memory executionCall = _signedExecutionCall(address(token), 0, _transferData(recipient, amount), 0);
        token.configureCallback(authority.addr, executionCall);

        bytes memory result = _call(authority.addr, executionCall);

        assertTrue(abi.decode(abi.decode(result, (bytes)), (bool)));
        assertTrue(token.callbackAttempted());
        assertFalse(token.callbackSucceeded());
        assertEq(token.callbackResult(), abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.transferCount(), 1);
        assertEq(_readNonce(), 1);
    }

    function test_SessionAuthorizationRejectsERC20TransferWithoutConsumingState() public {
        NoReturnTokenHarness token = new NoReturnTokenHarness();
        Vm.Wallet memory sessionKey = vm.createWallet("token-session-key");
        address recipient = address(0xBEEF);
        uint256 amount = 40;
        token.mint(authority.addr, amount);

        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (sessionKey.addr, address(token), IERC20.transfer.selector, 0, type(uint256).max, 1 ether, 1 ether)
        );
        _call(authority.addr, _signedExecutionCall(authority.addr, 0, registrationData, 0));
        assertEq(_readNonce(), 1);

        bytes memory transferData = _transferData(recipient, amount);
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.sessionAuthorizationDigest,
                (authority.addr, sessionKey.addr, address(token), 0, keccak256(transferData), 0, block.chainid)
            )
        );
        bytes memory signature = _sign(sessionKey.privateKey, abi.decode(digestResult, (bytes32)));
        bytes memory sessionCall = abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (authority.addr, sessionKey.addr, address(token), 0, transferData, 0, block.chainid, signature)
        );

        vm.expectRevert(VerbExecutor.SessionERC20TransferUnsupported.selector);
        _call(authority.addr, sessionCall);

        bytes memory policyResult = _call(authority.addr, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey.addr)));
        VerbExecutor.SessionPolicy memory policy = abi.decode(policyResult, (VerbExecutor.SessionPolicy));
        assertTrue(policy.exists);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.transferCount(), 0);
        assertEq(_readNonce(), 1);
    }

    function _execute(address target, uint256 value, bytes memory data, uint256 nonce)
        private
        returns (bytes memory returnData)
    {
        returnData = abi.decode(_call(authority.addr, _signedExecutionCall(target, value, data, nonce)), (bytes));
    }

    function _signedExecutionCall(address target, uint256 value, bytes memory data, uint256 nonce)
        private
        returns (bytes memory)
    {
        bytes memory signature = _sign(authority.privateKey, _authorizationDigest(target, value, data, nonce));
        return _executionCall(target, value, data, nonce, signature);
    }

    function _executionCall(address target, uint256 value, bytes memory data, uint256 nonce, bytes memory signature)
        private
        view
        returns (bytes memory)
    {
        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (authority.addr, target, value, data, nonce, 0, type(uint256).max, block.chainid, signature)
        );
    }

    function _authorizationDigest(address target, uint256 value, bytes memory data, uint256 nonce)
        private
        returns (bytes32)
    {
        bytes memory result = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (authority.addr, target, value, keccak256(data), nonce, 0, type(uint256).max, block.chainid)
            )
        );
        return abi.decode(result, (bytes32));
    }

    function _readNonce() private returns (uint256) {
        bytes memory result = _call(authority.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        return abi.decode(result, (uint256));
    }

    function _transferData(address recipient, uint256 amount) private pure returns (bytes memory) {
        return abi.encodeCall(IERC20.transfer, (recipient, amount));
    }

    function _sign(uint256 privateKey, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _call(address account, bytes memory data) private returns (bytes memory result) {
        (bool success, bytes memory callResult) = account.call(data);
        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
        }
        return callResult;
    }
}
