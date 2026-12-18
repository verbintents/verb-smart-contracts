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

contract AllowanceTokenHarness {
    error InsufficientBalance(address account, uint256 balance, uint256 amount);
    error InsufficientAllowance(address account, address spender, uint256 allowance, uint256 amount);

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
    }

    function approve(address spender, uint256 amount) external virtual returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address account, address recipient, uint256 amount) external virtual returns (bool) {
        _transferFrom(account, recipient, amount);
        return true;
    }

    function _transferFrom(address account, address recipient, uint256 amount) internal {
        uint256 currentAllowance = allowance[account][msg.sender];
        if (currentAllowance < amount) {
            revert InsufficientAllowance(account, msg.sender, currentAllowance, amount);
        }
        if (currentAllowance != type(uint256).max) {
            allowance[account][msg.sender] = currentAllowance - amount;
        }
        _transfer(account, recipient, amount);
    }

    function _transfer(address account, address recipient, uint256 amount) internal {
        uint256 balance = balanceOf[account];
        if (balance < amount) {
            revert InsufficientBalance(account, balance, amount);
        }
        balanceOf[account] = balance - amount;
        balanceOf[recipient] += amount;
    }
}

contract FalseReturnApprovalTokenHarness is AllowanceTokenHarness {
    function approve(address spender, uint256 amount) external override returns (bool) {
        allowance[msg.sender][spender] = amount;
        return false;
    }
}

contract NoReturnApprovalTokenHarness {
    mapping(address => mapping(address => uint256)) public allowance;

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
    }
}

contract RevertingApprovalTokenHarness is AllowanceTokenHarness {
    error ApprovalRejected();

    function approve(address, uint256) external pure override returns (bool) {
        revert ApprovalRejected();
    }
}

contract ZeroFirstApprovalTokenHarness is AllowanceTokenHarness {
    error MustResetAllowance();

    function approve(address spender, uint256 amount) external override returns (bool) {
        if (allowance[msg.sender][spender] != 0 && amount != 0) {
            revert MustResetAllowance();
        }
        allowance[msg.sender][spender] = amount;
        return true;
    }
}

contract FalseReturnTransferFromTokenHarness is AllowanceTokenHarness {
    function transferFrom(address account, address recipient, uint256 amount) external override returns (bool) {
        _transferFrom(account, recipient, amount);
        return false;
    }
}

contract RevertingTransferFromTokenHarness is AllowanceTokenHarness {
    error TransferFromRejected();

    uint256 public transferFromAttempts;

    function transferFrom(address, address, uint256) external override returns (bool) {
        transferFromAttempts++;
        revert TransferFromRejected();
    }
}

contract NoReturnTransferFromTokenHarness {
    error InsufficientBalance(address account, uint256 balance, uint256 amount);
    error InsufficientAllowance(address account, address spender, uint256 allowance, uint256 amount);

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transferFrom(address account, address recipient, uint256 amount) external {
        uint256 currentAllowance = allowance[account][msg.sender];
        if (currentAllowance < amount) {
            revert InsufficientAllowance(account, msg.sender, currentAllowance, amount);
        }
        if (currentAllowance != type(uint256).max) {
            allowance[account][msg.sender] = currentAllowance - amount;
        }

        uint256 balance = balanceOf[account];
        if (balance < amount) {
            revert InsufficientBalance(account, balance, amount);
        }
        balanceOf[account] = balance - amount;
        balanceOf[recipient] += amount;
    }
}

contract TokenSpenderHarness {
    function pull(AllowanceTokenHarness token, address account, address recipient, uint256 amount)
        external
        payable
        returns (bool)
    {
        return token.transferFrom(account, recipient, amount);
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
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(token.balanceOf(address(0xBEEF)), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApprovalAcceptsTrueReturn() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        address spender = address(0xCAFE);
        bytes memory returnData = _execute(address(token), 0, abi.encodeCall(IERC20.approve, (spender, 45)), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.allowance(authority.addr, spender), 45);
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20ApprovalRejectsFalseReturnAndRollsBackStateAndNonce() public {
        FalseReturnApprovalTokenHarness token = new FalseReturnApprovalTokenHarness();
        address spender = address(0xCAFE);
        bytes memory data = abi.encodeCall(IERC20.approve, (spender, 45));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token)));
        _call(authority.addr, executionCall);

        assertEq(token.allowance(authority.addr, spender), 0);
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApprovalAcceptsNoReturnData() public {
        NoReturnApprovalTokenHarness token = new NoReturnApprovalTokenHarness();
        address spender = address(0xCAFE);
        bytes memory returnData = _execute(address(token), 0, abi.encodeCall(IERC20.approve, (spender, 45)), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.allowance(authority.addr, spender), 45);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20ApprovalRevertBubblesAndRollsBackNonce() public {
        RevertingApprovalTokenHarness token = new RevertingApprovalTokenHarness();
        address spender = address(0xCAFE);
        bytes memory data = abi.encodeCall(IERC20.approve, (spender, 45));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(RevertingApprovalTokenHarness.ApprovalRejected.selector);
        _call(authority.addr, executionCall);

        assertEq(token.allowance(authority.addr, spender), 0);
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApprovalSupportsZeroFirstAllowanceUpdates() public {
        ZeroFirstApprovalTokenHarness token = new ZeroFirstApprovalTokenHarness();
        address spender = address(0xCAFE);
        vm.prank(authority.addr);
        assertTrue(token.approve(spender, 10));

        bytes memory returnData = _execute(address(token), 0, abi.encodeCall(IERC20.approve, (spender, 45)), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.allowance(authority.addr, spender), 45);
        assertEq(token.balanceOf(authority.addr), 0);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20TransferFromAcceptsTrueReturn() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("owner-transfer-from-token-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 80);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 60));

        bytes memory returnData =
            _execute(address(token), 0, abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35)), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.balanceOf(tokenOwner.addr), 45);
        assertEq(token.balanceOf(recipient), 35);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 25);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20TransferFromRejectsFalseReturnAndRollsBackStateAndNonce() public {
        FalseReturnTransferFromTokenHarness token = new FalseReturnTransferFromTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("false-transfer-from-token-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 80);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 60));
        bytes memory data = abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token)));
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(tokenOwner.addr), 80);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 60);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferFromAcceptsNoReturnData() public {
        NoReturnTransferFromTokenHarness token = new NoReturnTransferFromTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("no-return-transfer-from-token-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 80);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 60));

        bytes memory returnData =
            _execute(address(token), 0, abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35)), 0);

        assertTrue(abi.decode(returnData, (bool)));
        assertEq(token.balanceOf(tokenOwner.addr), 45);
        assertEq(token.balanceOf(recipient), 35);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 25);
        assertEq(_readNonce(), 1);
    }

    function test_ERC20TransferFromRevertBubblesAndRollsBackStateAndNonce() public {
        RevertingTransferFromTokenHarness token = new RevertingTransferFromTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("reverting-transfer-from-token-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 80);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 60));
        bytes memory data = abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(RevertingTransferFromTokenHarness.TransferFromRejected.selector);
        _call(authority.addr, executionCall);

        assertEq(token.transferFromAttempts(), 0);
        assertEq(token.balanceOf(tokenOwner.addr), 80);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 60);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferFromInsufficientAllowancePreservesBalancesAndNonce() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("insufficient-transfer-from-allowance-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 80);
        bytes memory data = abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                AllowanceTokenHarness.InsufficientAllowance.selector, tokenOwner.addr, authority.addr, 0, 35
            )
        );
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(tokenOwner.addr), 80);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20TransferFromInsufficientBalanceRollsBackAllowanceAndNonce() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("insufficient-transfer-from-balance-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 5);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 60));
        bytes memory data = abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 35));
        bytes memory executionCall = _signedExecutionCall(address(token), 0, data, 0);

        vm.expectRevert(
            abi.encodeWithSelector(AllowanceTokenHarness.InsufficientBalance.selector, tokenOwner.addr, 5, 35)
        );
        _call(authority.addr, executionCall);

        assertEq(token.balanceOf(tokenOwner.addr), 5);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 60);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApproveAndTransferFromRejectNoCodeTargets() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("no-code-target-token-owner");
        address recipient = address(0xBEEF);
        address noCodeTarget = address(0xDEAD);
        token.mint(authority.addr, 10);
        token.mint(tokenOwner.addr, 20);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 15));
        bytes memory approveExecution =
            _signedExecutionCall(noCodeTarget, 0, abi.encodeCall(IERC20.approve, (recipient, 5)), 0);
        bytes memory transferFromExecution = _signedExecutionCall(
            noCodeTarget, 0, abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 5)), 0
        );
        bytes memory transferExecution =
            _signedExecutionCall(noCodeTarget, 0, abi.encodeCall(IERC20.transfer, (recipient, 5)), 0);

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, noCodeTarget));
        _call(authority.addr, transferExecution);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidERC20Token.selector, noCodeTarget));
        _call(authority.addr, approveExecution);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidERC20Token.selector, noCodeTarget));
        _call(authority.addr, transferFromExecution);

        assertEq(token.balanceOf(authority.addr), 10);
        assertEq(token.balanceOf(tokenOwner.addr), 20);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(authority.addr, recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 15);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApproveAndTransferFromRejectMalformedCalldata() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("malformed-token-calldata-owner");
        address spender = address(0xCAFE);
        address recipient = address(0xBEEF);
        token.mint(authority.addr, 10);
        token.mint(tokenOwner.addr, 20);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 15));
        bytes memory malformedApprove = abi.encodePacked(abi.encodeCall(IERC20.approve, (spender, 5)), hex"00");
        bytes memory malformedTransferFrom =
            abi.encodePacked(abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 5)), hex"00");
        bytes memory approveExecution = _signedExecutionCall(address(token), 0, malformedApprove, 0);
        bytes memory transferFromExecution = _signedExecutionCall(address(token), 0, malformedTransferFrom, 0);

        vm.expectRevert(VerbExecutor.InvalidERC20ApproveCalldata.selector);
        _call(authority.addr, approveExecution);

        vm.expectRevert(VerbExecutor.InvalidERC20TransferFromCalldata.selector);
        _call(authority.addr, transferFromExecution);

        assertEq(token.balanceOf(authority.addr), 10);
        assertEq(token.balanceOf(tokenOwner.addr), 20);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(authority.addr, spender), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 15);
        assertEq(_readNonce(), 0);
    }

    function test_ERC20ApproveAndTransferFromRejectNonZeroETHValue() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory tokenOwner = vm.createWallet("nonzero-value-token-owner");
        address spender = address(0xCAFE);
        address recipient = address(0xBEEF);
        token.mint(authority.addr, 10);
        token.mint(tokenOwner.addr, 20);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 15));
        bytes memory approveExecution =
            _signedExecutionCall(address(token), 1, abi.encodeCall(IERC20.approve, (spender, 5)), 0);
        bytes memory transferFromExecution = _signedExecutionCall(
            address(token), 1, abi.encodeCall(IERC20.transferFrom, (tokenOwner.addr, recipient, 5)), 0
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ERC20ApproveCannotSendETH.selector, 1));
        _call(authority.addr, approveExecution);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ERC20TransferFromCannotSendETH.selector, 1));
        _call(authority.addr, transferFromExecution);

        assertEq(token.balanceOf(authority.addr), 10);
        assertEq(token.balanceOf(tokenOwner.addr), 20);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(authority.addr, spender), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 15);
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

    function test_SessionAuthorizationRejectsERC20ApprovalWithoutConsumingState() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        TokenSpenderHarness spender = new TokenSpenderHarness();
        Vm.Wallet memory sessionKey = vm.createWallet("token-approval-session");
        address recipient = address(0xBEEF);
        uint256 amount = 40;
        token.mint(authority.addr, amount);
        _registerSession(sessionKey, address(token), IERC20.approve.selector);

        bytes memory approvalData = abi.encodeCall(AllowanceTokenHarness.approve, (address(spender), amount));
        bytes memory sessionCall = _sessionExecutionCall(sessionKey, address(token), 0, approvalData, 0);

        vm.expectRevert(VerbExecutor.SessionERC20ApprovalUnsupported.selector);
        _call(authority.addr, sessionCall);

        VerbExecutor.SessionPolicy memory policy = _readSessionPolicy(sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(token.allowance(authority.addr, address(spender)), 0);
        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(_readNonce(), 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                AllowanceTokenHarness.InsufficientAllowance.selector, authority.addr, address(spender), 0, 1
            )
        );
        _call(address(spender), abi.encodeCall(TokenSpenderHarness.pull, (token, authority.addr, recipient, 1)));
        assertEq(token.balanceOf(authority.addr), amount);
        assertEq(token.allowance(authority.addr, address(spender)), 0);
        assertEq(_readSessionPolicy(sessionKey.addr).nonce, 0);
    }

    function test_PreexistingAllowanceCanBeUsedByExternalSpenderAndPermittedSessionTarget() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        TokenSpenderHarness spender = new TokenSpenderHarness();
        Vm.Wallet memory sessionKey = vm.createWallet("allowance-spender-session");
        address externalRecipient = address(0xBEEF);
        address sessionRecipient = address(0xCAFE);
        token.mint(authority.addr, 100);

        bytes memory approvalData = abi.encodeCall(AllowanceTokenHarness.approve, (address(spender), 100));
        assertTrue(abi.decode(_execute(address(token), 0, approvalData, 0), (bool)));
        assertEq(token.allowance(authority.addr, address(spender)), 100);
        assertEq(_readNonce(), 1);

        assertTrue(
            abi.decode(
                _call(
                    address(spender),
                    abi.encodeCall(TokenSpenderHarness.pull, (token, authority.addr, externalRecipient, 20))
                ),
                (bool)
            )
        );
        assertEq(token.balanceOf(externalRecipient), 20);
        assertEq(token.allowance(authority.addr, address(spender)), 80);

        _registerSession(sessionKey, address(spender), TokenSpenderHarness.pull.selector, 0.2 ether, 0.5 ether);
        bytes memory pullData = abi.encodeCall(TokenSpenderHarness.pull, (token, authority.addr, sessionRecipient, 30));
        bytes memory sessionCall = _sessionExecutionCall(sessionKey, address(spender), 0.1 ether, pullData, 0);
        _call(authority.addr, sessionCall);

        VerbExecutor.SessionPolicy memory policy = _readSessionPolicy(sessionKey.addr);
        assertEq(policy.nonce, 1);
        assertEq(policy.spent, 0.1 ether);
        assertEq(token.balanceOf(authority.addr), 50);
        assertEq(token.balanceOf(externalRecipient), 20);
        assertEq(token.balanceOf(sessionRecipient), 30);
        assertEq(token.allowance(authority.addr, address(spender)), 50);
        assertEq(authority.addr.balance, 9.9 ether);
        assertEq(_readNonce(), 2);
    }

    function test_SessionTransferFromIsRejectedWithoutConsumingState() public {
        AllowanceTokenHarness token = new AllowanceTokenHarness();
        Vm.Wallet memory sessionKey = vm.createWallet("transfer-from-session");
        Vm.Wallet memory tokenOwner = vm.createWallet("transfer-from-token-owner");
        address recipient = address(0xBEEF);
        token.mint(tokenOwner.addr, 90);
        vm.prank(tokenOwner.addr);
        assertTrue(token.approve(authority.addr, 70));
        _registerSession(sessionKey, address(token), IERC20.transferFrom.selector);

        bytes memory transferFromData =
            abi.encodeCall(AllowanceTokenHarness.transferFrom, (tokenOwner.addr, recipient, 45));
        bytes memory sessionCall = _sessionExecutionCall(sessionKey, address(token), 0, transferFromData, 0);

        vm.expectRevert(VerbExecutor.SessionERC20TransferFromUnsupported.selector);
        _call(authority.addr, sessionCall);

        VerbExecutor.SessionPolicy memory policy = _readSessionPolicy(sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(token.balanceOf(tokenOwner.addr), 90);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.allowance(tokenOwner.addr, authority.addr), 70);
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

    function _registerSession(Vm.Wallet memory sessionKey, address target, bytes4 selector) private {
        _registerSession(sessionKey, target, selector, 1 ether, 1 ether);
    }

    function _registerSession(
        Vm.Wallet memory sessionKey,
        address target,
        bytes4 selector,
        uint256 maxValuePerTransaction,
        uint256 maxCumulativeValue
    ) private {
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (sessionKey.addr, target, selector, 0, type(uint256).max, maxValuePerTransaction, maxCumulativeValue)
        );
        _call(authority.addr, _signedExecutionCall(authority.addr, 0, registrationData, _readNonce()));
    }

    function _sessionExecutionCall(
        Vm.Wallet memory sessionKey,
        address target,
        uint256 value,
        bytes memory data,
        uint256 nonce
    ) private returns (bytes memory) {
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.sessionAuthorizationDigest,
                (authority.addr, sessionKey.addr, target, value, keccak256(data), nonce, block.chainid)
            )
        );
        bytes memory signature = _sign(sessionKey.privateKey, abi.decode(digestResult, (bytes32)));
        return abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (authority.addr, sessionKey.addr, target, value, data, nonce, block.chainid, signature)
        );
    }

    function _readSessionPolicy(address sessionKey) private returns (VerbExecutor.SessionPolicy memory policy) {
        bytes memory result = _call(authority.addr, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey)));
        policy = abi.decode(result, (VerbExecutor.SessionPolicy));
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
