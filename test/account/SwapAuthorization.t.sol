// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract SwapMockToken is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }
}

contract SwapFeeToken is ERC20 {
    address public immutable feeRecipient;

    constructor(string memory name_, string memory symbol_, address feeRecipient_) ERC20(name_, symbol_) {
        feeRecipient = feeRecipient_;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0) && amount != 0) {
            uint256 fee = amount / 10;
            super._update(from, to, amount - fee);
            super._update(from, feeRecipient, fee);
        } else {
            super._update(from, to, amount);
        }
    }
}

contract SwapRebaseToken is ERC20 {
    constructor() ERC20("Rebase", "RBS") {}

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function rebaseUp(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function rebaseDown(address account, uint256 amount) external {
        _burn(account, amount);
    }
}

contract SwapCallbackToken is ERC20 {
    address public callbackAccount;
    bytes public callbackData;
    bool public callbackAttempted;
    bool public callbackSucceeded;
    bytes public callbackResult;

    constructor() ERC20("Callback Input", "CBI") {}

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function configureCallback(address account, bytes calldata data) external {
        callbackAccount = account;
        callbackData = data;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        bool transferred = super.transferFrom(from, to, amount);
        if (!callbackAttempted && callbackAccount != address(0)) {
            callbackAttempted = true;
            (callbackSucceeded, callbackResult) = callbackAccount.call(callbackData);
        }
        return transferred;
    }
}

contract SwapApprovalEdgeToken {
    enum ApprovalBehavior {
        NoReturn,
        FalseReturn,
        Revert
    }

    error ApprovalRejected();
    error InsufficientBalance(address account, uint256 balance, uint256 amount);
    error InsufficientAllowance(address account, address spender, uint256 allowance, uint256 amount);

    ApprovalBehavior public immutable approvalBehavior;
    mapping(address account => uint256 balance) public balanceOf;
    mapping(address account => mapping(address spender => uint256 amount)) public allowance;

    constructor(ApprovalBehavior approvalBehavior_) {
        approvalBehavior = approvalBehavior_;
    }

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address account, address recipient, uint256 amount) external returns (bool) {
        uint256 currentAllowance = allowance[account][msg.sender];
        if (currentAllowance < amount) {
            revert InsufficientAllowance(account, msg.sender, currentAllowance, amount);
        }
        if (currentAllowance != type(uint256).max) {
            allowance[account][msg.sender] = currentAllowance - amount;
        }
        _transfer(account, recipient, amount);
        return true;
    }

    fallback() external {
        if (msg.sig != IERC20.approve.selector) {
            revert ApprovalRejected();
        }
        if (approvalBehavior == ApprovalBehavior.Revert) {
            revert ApprovalRejected();
        }

        (address spender, uint256 amount) = abi.decode(msg.data[4:], (address, uint256));
        allowance[msg.sender][spender] = amount;
        if (approvalBehavior == ApprovalBehavior.NoReturn) {
            assembly ("memory-safe") {
                return(0, 0)
            }
        }
        if (approvalBehavior == ApprovalBehavior.FalseReturn) {
            assembly ("memory-safe") {
                mstore(0, 0)
                return(0, 0x20)
            }
        }
        assembly ("memory-safe") {
            mstore(0, 1)
            return(0, 0x20)
        }
    }

    function _transfer(address from, address to, uint256 amount) private {
        uint256 balance = balanceOf[from];
        if (balance < amount) {
            revert InsufficientBalance(from, balance, amount);
        }
        balanceOf[from] = balance - amount;
        balanceOf[to] += amount;
    }
}

contract SwapBatchRecorder {
    uint256 public callCount;
    uint256 public recordedValue;

    function record(uint256 value) external {
        callCount++;
        recordedValue = value;
    }
}

contract SwapMockRouter {
    using SafeERC20 for IERC20;

    error RouterSwapReverted();

    uint256 public outputAmount;
    bool public shouldRevert;
    uint256 public callCount;
    uint256 public observedAllowance;
    uint256 public allowanceAfterCallback;
    address public observedTokenIn;
    address public observedTokenOut;
    address public observedRecipient;
    uint256 public observedAmountIn;
    uint256 public observedAmountOutMin;
    uint256 public observedDeadline;
    uint256 public spendAmount;
    uint256 public rebaseAmount;
    bool public rebasePositive;
    address public outputRecipientOverride;
    address public actualOutputRecipient;
    address public reentrancyAccount;
    bytes public reentrancyCall;
    bool public reentrancyAttempted;
    bool public reentrancySucceeded;
    bytes public reentrancyResult;

    function configure(uint256 outputAmount_, bool shouldRevert_) external {
        outputAmount = outputAmount_;
        shouldRevert = shouldRevert_;
    }

    function configureReentrancy(address account, bytes calldata callData) external {
        reentrancyAccount = account;
        reentrancyCall = callData;
    }

    function configureSpendAmount(uint256 spendAmount_) external {
        spendAmount = spendAmount_;
    }

    function configureOutputRecipient(address recipient) external {
        outputRecipientOverride = recipient;
    }

    function configureRebase(uint256 amount, bool positive) external {
        rebaseAmount = amount;
        rebasePositive = positive;
    }

    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        uint256 deadline
    ) external {
        if (shouldRevert) {
            revert RouterSwapReverted();
        }

        callCount++;
        observedAllowance = IERC20(tokenIn).allowance(msg.sender, address(this));
        observedTokenIn = tokenIn;
        observedTokenOut = tokenOut;
        observedRecipient = recipient;
        observedAmountIn = amountIn;
        observedAmountOutMin = amountOutMin;
        observedDeadline = deadline;
        if (reentrancyAccount != address(0)) {
            reentrancyAttempted = true;
            (reentrancySucceeded, reentrancyResult) = reentrancyAccount.call(reentrancyCall);
        }
        allowanceAfterCallback = IERC20(tokenIn).allowance(msg.sender, address(this));
        uint256 actualInput = spendAmount == 0 ? amountIn : spendAmount;
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), actualInput);
        address actualRecipient = outputRecipientOverride == address(0) ? recipient : outputRecipientOverride;
        actualOutputRecipient = actualRecipient;
        if (outputAmount != 0) {
            IERC20(tokenOut).safeTransfer(actualRecipient, outputAmount);
        }
        if (rebaseAmount != 0) {
            bytes4 rebaseSelector =
                rebasePositive ? SwapRebaseToken.rebaseUp.selector : SwapRebaseToken.rebaseDown.selector;
            (bool success, bytes memory result) =
                tokenOut.call(abi.encodeWithSelector(rebaseSelector, actualRecipient, rebaseAmount));
            if (!success) {
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
        }
    }
}

contract SwapAuthorizationTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    Vm.Wallet private authority;
    SwapMockToken private tokenIn;
    SwapMockToken private tokenOut;
    SwapMockRouter private router;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authority = vm.createWallet("swap-authorization-authority");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);

        tokenIn = new SwapMockToken("Input", "IN");
        tokenOut = new SwapMockToken("Output", "OUT");
        router = new SwapMockRouter();
        tokenIn.mint(authority.addr, 1_000);
        tokenOut.mint(address(router), 1_000);
        router.configure(100, false);
    }

    function test_ValidSignedSwapUsesExactApprovalAndEnforcesMinimumOutput() public {
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        uint256 amountOut = abi.decode(_call(authority.addr, callData), (uint256));

        assertEq(amountOut, 100);
        assertEq(router.callCount(), 1);
        assertEq(router.observedAllowance(), 100);
        assertEq(router.observedTokenIn(), address(tokenIn));
        assertEq(router.observedTokenOut(), address(tokenOut));
        assertEq(router.observedRecipient(), authority.addr);
        assertEq(router.observedAmountIn(), 100);
        assertEq(router.observedAmountOutMin(), 90);
        assertEq(router.observedDeadline(), type(uint256).max);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.balanceOf(address(router)), 100);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(tokenOut.balanceOf(address(router)), 900);
        assertEq(_readNonce(), 1);
    }

    function test_SwapSignatureBindsRouterTokensAndAmounts() public {
        SwapMockRouter otherRouter = new SwapMockRouter();
        SwapMockToken otherInput = new SwapMockToken("Other Input", "OIN");
        SwapMockToken otherOutput = new SwapMockToken("Other Output", "OOUT");
        bytes memory signature = _signature(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(
            authority.addr,
            _swapCall(
                address(otherRouter),
                address(tokenIn),
                address(tokenOut),
                100,
                90,
                0,
                0,
                type(uint256).max,
                block.chainid,
                signature
            )
        );
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(
            authority.addr,
            _swapCall(
                address(router),
                address(otherInput),
                address(tokenOut),
                100,
                90,
                0,
                0,
                type(uint256).max,
                block.chainid,
                signature
            )
        );
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(
            authority.addr,
            _swapCall(
                address(router),
                address(tokenIn),
                address(otherOutput),
                100,
                90,
                0,
                0,
                type(uint256).max,
                block.chainid,
                signature
            )
        );
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(
            authority.addr,
            _swapCall(
                address(router),
                address(tokenIn),
                address(tokenOut),
                101,
                90,
                0,
                0,
                type(uint256).max,
                block.chainid,
                signature
            )
        );
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _call(
            authority.addr,
            _swapCall(
                address(router),
                address(tokenIn),
                address(tokenOut),
                100,
                91,
                0,
                0,
                type(uint256).max,
                block.chainid,
                signature
            )
        );

        assertEq(_readNonce(), 0);
        assertEq(router.callCount(), 0);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
    }

    function test_ExpiredSwapAuthorizationIsRejected() public {
        uint256 validUntil = block.timestamp + 5;
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, validUntil, block.chainid
        );
        vm.warp(validUntil + 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.AuthorizationExpired.selector, validUntil + 1, validUntil));
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(router.callCount(), 0);
    }

    function test_NotYetValidSwapAuthorizationIsRejected() public {
        uint256 validAfter = block.timestamp + 100;
        uint256 validUntil = validAfter + 100;
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, validAfter, validUntil, block.chainid
        );

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.AuthorizationNotYetValid.selector, block.timestamp, validAfter)
        );
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(router.callCount(), 0);
    }

    function test_WrongChainSwapAuthorizationIsRejected() public {
        uint256 wrongChainId = block.chainid + 1;
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, wrongChainId
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ChainIdMismatch.selector, wrongChainId, block.chainid));
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(router.callCount(), 0);
    }

    function test_ReplayedSwapAuthorizationIsRejected() public {
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        _call(authority.addr, callData);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _call(authority.addr, callData);

        assertEq(_readNonce(), 1);
        assertEq(router.callCount(), 1);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
    }

    function test_RouterRevertRollsBackNonceApprovalAndTokenState() public {
        _setPreexistingAllowance(37);
        router.configure(100, true);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(SwapMockRouter.RouterSwapReverted.selector);
        _call(authority.addr, callData);

        _assertFailedSwapState(37);
    }

    function test_InsufficientOutputRevertsAndRollsBackSwapState() public {
        _setPreexistingAllowance(41);
        router.configure(89, false);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SwapSlippageExceeded.selector, 89, 90));
        _call(authority.addr, callData);

        _assertFailedSwapState(41);
    }

    function test_ReentrantSwapAttemptIsRejectedWithoutBlockingTheAuthorizedSwap() public {
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        router.configureReentrancy(authority.addr, callData);

        _call(authority.addr, callData);

        assertTrue(router.reentrancyAttempted());
        assertFalse(router.reentrancySucceeded());
        assertEq(router.reentrancyResult(), abi.encodeWithSelector(VerbExecutor.SwapReentrancy.selector));
        assertEq(router.callCount(), 1);
        assertEq(_readNonce(), 1);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
    }

    function test_RouterCallbackAcceptsSeparatelySignedNextNonceOwnerApproval() public {
        bytes memory approvalData = abi.encodeCall(IERC20.approve, (address(router), 200));
        bytes memory nestedOwnerCall =
            _signedOwnerExecutionCallWithSigner(address(tokenIn), 0, approvalData, 1, authority.privateKey);
        bytes memory swapCall = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        _setPreexistingAllowance(13);
        router.configureSpendAmount(150);
        router.configureReentrancy(authority.addr, nestedOwnerCall);

        _call(authority.addr, swapCall);

        assertTrue(router.reentrancyAttempted());
        assertTrue(router.reentrancySucceeded());
        assertTrue(abi.decode(abi.decode(router.reentrancyResult(), (bytes)), (bool)));
        assertEq(router.observedAllowance(), 100);
        assertEq(router.allowanceAfterCallback(), 200);
        assertEq(_readNonce(), 2);
        assertEq(tokenIn.balanceOf(authority.addr), 850);
        assertEq(tokenIn.balanceOf(address(router)), 150);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 13);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(router.callCount(), 1);
    }

    function test_RouterCallbackRejectsInvalidNextNonceOwnerSignature() public {
        Vm.Wallet memory unauthorized = vm.createWallet("swap-callback-unauthorized");
        bytes memory approvalData = abi.encodeCall(IERC20.approve, (address(router), 200));
        bytes memory nestedOwnerCall =
            _signedOwnerExecutionCallWithSigner(address(tokenIn), 0, approvalData, 1, unauthorized.privateKey);
        bytes memory swapCall = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        router.configureReentrancy(authority.addr, nestedOwnerCall);

        _call(authority.addr, swapCall);

        assertTrue(router.reentrancyAttempted());
        assertFalse(router.reentrancySucceeded());
        assertEq(
            router.reentrancyResult(),
            abi.encodeWithSelector(VerbExecutor.UnauthorizedSigner.selector, unauthorized.addr, authority.addr)
        );
        assertEq(router.observedAllowance(), 100);
        assertEq(router.allowanceAfterCallback(), 100);
        assertEq(_readNonce(), 1);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.balanceOf(address(router)), 100);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(router.callCount(), 1);
    }

    function test_PreexistingRouterAllowanceIsRestoredAfterSuccessfulSwap() public {
        _setPreexistingAllowance(37);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        _call(authority.addr, callData);

        assertEq(router.observedAllowance(), 100);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 37);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.balanceOf(address(router)), 100);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(_readNonce(), 1);
    }

    function test_RouterMayConsumeLessThanAuthorizedAmountIn() public {
        _setPreexistingAllowance(23);
        router.configureSpendAmount(40);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        _call(authority.addr, callData);

        assertEq(router.observedAllowance(), 100);
        assertEq(tokenIn.balanceOf(authority.addr), 960);
        assertEq(tokenIn.balanceOf(address(router)), 40);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 23);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(_readNonce(), 1);
    }

    function test_RouterCannotConsumeMoreThanTemporaryAllowance() public {
        _setPreexistingAllowance(29);
        router.configureSpendAmount(101);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert();
        _call(authority.addr, callData);

        _assertFailedSwapState(29);
    }

    function test_OutputSentAwayFromAccountFailsBalanceDeltaCheckAndRollsBack() public {
        address attacker = address(0xCAFE);
        router.configureOutputRecipient(attacker);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SwapSlippageExceeded.selector, 0, 90));
        _call(authority.addr, callData);

        _assertFailedSwapState(0);
        assertEq(tokenOut.balanceOf(attacker), 0);
        assertEq(router.actualOutputRecipient(), address(0));
    }

    function test_FeeOnTransferInputUsesSignedAllowanceAndRestoresPriorAllowance() public {
        address feeRecipient = address(0xFEE);
        SwapFeeToken feeToken = new SwapFeeToken("Fee Input", "FIN", feeRecipient);
        feeToken.mint(authority.addr, 1_000);
        _setPreexistingAllowanceFor(IERC20(address(feeToken)), 17);
        bytes memory callData = _signedSwapCall(
            address(router), address(feeToken), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        _call(authority.addr, callData);

        assertEq(feeToken.allowance(authority.addr, address(router)), 17);
        assertEq(feeToken.balanceOf(authority.addr), 900);
        assertEq(feeToken.balanceOf(address(router)), 90);
        assertEq(feeToken.balanceOf(feeRecipient), 10);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(_readNonce(), 1);
    }

    function test_FeeOnTransferOutputUsesNetBalanceIncreaseForSlippage() public {
        address feeRecipient = address(0xFEE);
        SwapFeeToken feeToken = new SwapFeeToken("Fee Output", "FOUT", feeRecipient);
        feeToken.mint(address(router), 1_000);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(feeToken), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        uint256 amountOut = abi.decode(_call(authority.addr, callData), (uint256));

        assertEq(amountOut, 90);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(feeToken.balanceOf(authority.addr), 90);
        assertEq(feeToken.balanceOf(address(router)), 900);
        assertEq(feeToken.balanceOf(feeRecipient), 10);
        assertEq(_readNonce(), 1);
    }

    function test_PositiveOutputRebaseCountsTowardActualBalanceIncrease() public {
        SwapRebaseToken rebaseToken = new SwapRebaseToken();
        router.configure(0, false);
        router.configureRebase(90, true);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(rebaseToken), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        uint256 amountOut = abi.decode(_call(authority.addr, callData), (uint256));

        assertEq(amountOut, 90);
        assertEq(rebaseToken.balanceOf(authority.addr), 90);
        assertEq(rebaseToken.balanceOf(address(router)), 0);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(_readNonce(), 1);
    }

    function test_NegativeOutputRebaseBelowMinimumRollsBackSwap() public {
        SwapRebaseToken rebaseToken = new SwapRebaseToken();
        rebaseToken.mint(address(router), 1_000);
        router.configure(100, false);
        router.configureRebase(20, false);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(rebaseToken), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SwapSlippageExceeded.selector, 80, 90));
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenIn.balanceOf(address(router)), 0);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(rebaseToken.balanceOf(authority.addr), 0);
        assertEq(rebaseToken.balanceOf(address(router)), 1_000);
        assertEq(router.callCount(), 0);
    }

    function test_CallbackInputTokenCannotReenterSwapAndRollsThroughOuterSwap() public {
        SwapCallbackToken callbackToken = new SwapCallbackToken();
        callbackToken.mint(authority.addr, 1_000);
        bytes memory callData = _signedSwapCall(
            address(router), address(callbackToken), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        callbackToken.configureCallback(authority.addr, callData);

        _call(authority.addr, callData);

        assertTrue(callbackToken.callbackAttempted());
        assertFalse(callbackToken.callbackSucceeded());
        assertEq(callbackToken.callbackResult(), abi.encodeWithSelector(VerbExecutor.SwapReentrancy.selector));
        assertEq(callbackToken.balanceOf(authority.addr), 900);
        assertEq(callbackToken.balanceOf(address(router)), 100);
        assertEq(callbackToken.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(_readNonce(), 1);
    }

    function test_NoReturnApprovalTokenWorksWithSafeERC20() public {
        SwapApprovalEdgeToken edgeToken = new SwapApprovalEdgeToken(SwapApprovalEdgeToken.ApprovalBehavior.NoReturn);
        edgeToken.mint(authority.addr, 1_000);
        bytes memory callData = _signedSwapCall(
            address(router), address(edgeToken), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        _call(authority.addr, callData);

        assertEq(edgeToken.balanceOf(authority.addr), 900);
        assertEq(edgeToken.balanceOf(address(router)), 100);
        assertEq(edgeToken.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(_readNonce(), 1);
    }

    function test_FalseApprovalReturnRevertsAndRollsBackSwap() public {
        SwapApprovalEdgeToken edgeToken = new SwapApprovalEdgeToken(SwapApprovalEdgeToken.ApprovalBehavior.FalseReturn);
        edgeToken.mint(authority.addr, 1_000);
        bytes memory callData = _signedSwapCall(
            address(router), address(edgeToken), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(edgeToken)));
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(edgeToken.balanceOf(authority.addr), 1_000);
        assertEq(edgeToken.balanceOf(address(router)), 0);
        assertEq(edgeToken.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(router.callCount(), 0);
    }

    function test_RevertingApprovalRevertsAndRollsBackSwap() public {
        SwapApprovalEdgeToken edgeToken = new SwapApprovalEdgeToken(SwapApprovalEdgeToken.ApprovalBehavior.Revert);
        edgeToken.mint(authority.addr, 1_000);
        bytes memory callData = _signedSwapCall(
            address(router), address(edgeToken), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );

        vm.expectRevert(SwapApprovalEdgeToken.ApprovalRejected.selector);
        _call(authority.addr, callData);

        assertEq(_readNonce(), 0);
        assertEq(edgeToken.balanceOf(authority.addr), 1_000);
        assertEq(edgeToken.balanceOf(address(router)), 0);
        assertEq(edgeToken.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(router.callCount(), 0);
    }

    function test_BatchCanExecuteSeparatelyOwnerAuthorizedSwap() public {
        bytes memory swapCall = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 1, 0, type(uint256).max, block.chainid
        );
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = VerbExecutor.BatchCall({target: authority.addr, value: 0, data: swapCall});

        bytes[] memory results = abi.decode(_call(authority.addr, _signedBatchCall(calls, 0)), (bytes[]));

        assertEq(results.length, 1);
        assertEq(abi.decode(results[0], (uint256)), 100);
        assertEq(_readNonce(), 2);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
    }

    function test_FailedSwapInBatchRollsBackEarlierCallAndBothNonces() public {
        SwapBatchRecorder recorder = new SwapBatchRecorder();
        router.configure(100, true);
        bytes memory swapCall = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 1, 0, type(uint256).max, block.chainid
        );
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = VerbExecutor.BatchCall({
            target: address(recorder), value: 0, data: abi.encodeCall(SwapBatchRecorder.record, (77))
        });
        calls[1] = VerbExecutor.BatchCall({target: authority.addr, value: 0, data: swapCall});
        bytes memory batchCall = _signedBatchCall(calls, 0);

        vm.expectRevert(SwapMockRouter.RouterSwapReverted.selector);
        _call(authority.addr, batchCall);

        assertEq(recorder.callCount(), 0);
        assertEq(recorder.recordedValue(), 0);
        assertEq(_readNonce(), 0);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenIn.balanceOf(address(router)), 0);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(tokenOut.balanceOf(address(router)), 1_000);
        assertEq(router.callCount(), 0);
    }

    function test_SessionCannotExecuteSwapWithoutInnerOwnerAuthorization() public {
        Vm.Wallet memory sessionKey = vm.createWallet("swap-session-without-owner-auth");
        _registerSwapSession(sessionKey, 1, 1);
        bytes memory innerSwapCall = _swapCall(
            address(router),
            address(tokenIn),
            address(tokenOut),
            100,
            90,
            1,
            0,
            type(uint256).max,
            block.chainid,
            bytes("")
        );
        bytes memory sessionCall = _signedSessionCall(sessionKey, address(authority.addr), 0, innerSwapCall, 0);

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _call(authority.addr, sessionCall);

        VerbExecutor.SessionPolicy memory policy = _readSessionPolicy(sessionKey.addr);
        assertTrue(policy.exists);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(_readNonce(), 1);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(router.callCount(), 0);
    }

    function test_SessionETHLimitDoesNotTrackOwnerAuthorizedERC20Swap() public {
        Vm.Wallet memory sessionKey = vm.createWallet("swap-session-eth-limit");
        _registerSwapSession(sessionKey, 1, 1);
        bytes memory innerSwapCall = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 1, 0, type(uint256).max, block.chainid
        );
        bytes memory sessionCall = _signedSessionCall(sessionKey, address(authority.addr), 0, innerSwapCall, 0);

        _call(authority.addr, sessionCall);

        VerbExecutor.SessionPolicy memory policy = _readSessionPolicy(sessionKey.addr);
        assertEq(policy.nonce, 1);
        assertEq(policy.spent, 0);
        assertEq(policy.maxCumulativeValue, 1);
        assertEq(_readNonce(), 2);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
        assertEq(router.callCount(), 1);
    }

    function test_ExactSwapValidityBoundariesAreInclusive() public {
        uint256 timestamp = block.timestamp;
        bytes memory startsNow = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, timestamp, timestamp + 100, block.chainid
        );
        _call(authority.addr, startsNow);

        bytes memory expiresNow = _signedSwapCall(
            address(router),
            address(tokenIn),
            address(tokenOut),
            100,
            90,
            1,
            timestamp > 100 ? timestamp - 100 : 0,
            timestamp,
            block.chainid
        );
        _call(authority.addr, expiresNow);

        assertEq(_readNonce(), 2);
        assertEq(router.callCount(), 2);
        assertEq(tokenIn.balanceOf(authority.addr), 800);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 200);
    }

    function test_SwapNonceExhaustionRollsBackBeforeApproval() public {
        bytes32 nonceSlot = 0xb76b84b55c0081ead60cfe2f1f1e9959cc7c79aba64fe886ecffe6ece4e12fdd;
        vm.store(authority.addr, nonceSlot, bytes32(type(uint256).max));
        bytes memory callData = _signedSwapCall(
            address(router),
            address(tokenIn),
            address(tokenOut),
            100,
            90,
            type(uint256).max,
            0,
            type(uint256).max,
            block.chainid
        );

        vm.expectRevert(VerbExecutor.NonceExhausted.selector);
        _call(authority.addr, callData);

        assertEq(_readNonce(), type(uint256).max);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(router.callCount(), 0);
    }

    function test_RelayerCanSubmitSignedSwapWithoutSupplyingOperationValue() public {
        address relayer = address(0xBEEF);
        bytes memory callData = _signedSwapCall(
            address(router), address(tokenIn), address(tokenOut), 100, 90, 0, 0, type(uint256).max, block.chainid
        );
        vm.deal(relayer, 0);

        vm.prank(relayer);
        (bool success, bytes memory result) = authority.addr.call(callData);

        assertTrue(success);
        assertEq(abi.decode(result, (uint256)), 100);
        assertEq(relayer.balance, 0);
        assertEq(_readNonce(), 1);
        assertEq(tokenIn.balanceOf(authority.addr), 900);
        assertEq(tokenIn.allowance(authority.addr, address(router)), 0);
        assertEq(tokenOut.balanceOf(authority.addr), 100);
    }

    function _assertFailedSwapState(uint256 expectedAllowance) private {
        assertEq(_readNonce(), 0);
        assertEq(router.callCount(), 0);
        assertEq(router.observedAllowance(), 0);
        assertEq(tokenIn.balanceOf(authority.addr), 1_000);
        assertEq(tokenIn.balanceOf(address(router)), 0);
        assertEq(tokenIn.allowance(authority.addr, address(router)), expectedAllowance);
        assertEq(tokenOut.balanceOf(authority.addr), 0);
        assertEq(tokenOut.balanceOf(address(router)), 1_000);
    }

    function _signedSwapCall(
        address routerAddress,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private returns (bytes memory) {
        return _swapCall(
            routerAddress,
            inputToken,
            outputToken,
            amountIn,
            amountOutMin,
            nonce,
            validAfter,
            validUntil,
            chainId,
            _signature(
                routerAddress, inputToken, outputToken, amountIn, amountOutMin, nonce, validAfter, validUntil, chainId
            )
        );
    }

    function _swapCall(
        address routerAddress,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes memory signature
    ) private view returns (bytes memory) {
        return abi.encodeCall(
            VerbExecutor.executeSwapAuthorized,
            (
                authority.addr,
                routerAddress,
                inputToken,
                outputToken,
                amountIn,
                amountOutMin,
                nonce,
                validAfter,
                validUntil,
                chainId,
                signature
            )
        );
    }

    function _setPreexistingAllowance(uint256 amount) private {
        _setPreexistingAllowanceFor(IERC20(address(tokenIn)), amount);
    }

    function _setPreexistingAllowanceFor(IERC20 token, uint256 amount) private {
        vm.prank(authority.addr);
        assertTrue(token.approve(address(router), amount));
    }

    function _registerSwapSession(Vm.Wallet memory sessionKey, uint256 maxPerTransaction, uint256 maxCumulative)
        private
    {
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                sessionKey.addr,
                authority.addr,
                VerbExecutor.executeSwapAuthorized.selector,
                0,
                type(uint256).max,
                maxPerTransaction,
                maxCumulative
            )
        );
        _call(authority.addr, _signedOwnerExecutionCall(authority.addr, 0, registrationData));
    }

    function _signedOwnerExecutionCall(address callTarget, uint256 value, bytes memory data)
        private
        returns (bytes memory)
    {
        uint256 nonce = _readNonce();
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (authority.addr, callTarget, value, keccak256(data), nonce, validAfter, validUntil, chainId)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, abi.decode(digestResult, (bytes32)));
        bytes memory signature = abi.encodePacked(r, s, v);
        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (authority.addr, callTarget, value, data, nonce, validAfter, validUntil, chainId, signature)
        );
    }

    function _signedOwnerExecutionCallWithSigner(
        address callTarget,
        uint256 value,
        bytes memory data,
        uint256 nonce,
        uint256 signerPrivateKey
    ) private returns (bytes memory) {
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (authority.addr, callTarget, value, keccak256(data), nonce, validAfter, validUntil, chainId)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPrivateKey, abi.decode(digestResult, (bytes32)));
        bytes memory signature = abi.encodePacked(r, s, v);
        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (authority.addr, callTarget, value, data, nonce, validAfter, validUntil, chainId, signature)
        );
    }

    function _signedSessionCall(
        Vm.Wallet memory sessionKey,
        address callTarget,
        uint256 value,
        bytes memory data,
        uint256 nonce
    ) private returns (bytes memory) {
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.sessionAuthorizationDigest,
                (authority.addr, sessionKey.addr, callTarget, value, keccak256(data), nonce, block.chainid)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sessionKey.privateKey, abi.decode(digestResult, (bytes32)));
        bytes memory signature = abi.encodePacked(r, s, v);
        return abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (authority.addr, sessionKey.addr, callTarget, value, data, nonce, block.chainid, signature)
        );
    }

    function _readSessionPolicy(address sessionKey) private returns (VerbExecutor.SessionPolicy memory policy) {
        policy = abi.decode(
            _call(authority.addr, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey))),
            (VerbExecutor.SessionPolicy)
        );
    }

    function _signedBatchCall(VerbExecutor.BatchCall[] memory calls, uint256 nonce) private returns (bytes memory) {
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.batchAuthorizationDigest, (authority.addr, calls, nonce, validAfter, validUntil, chainId)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, abi.decode(digestResult, (bytes32)));
        bytes memory signature = abi.encodePacked(r, s, v);
        return abi.encodeCall(
            VerbExecutor.executeBatchAuthorized,
            (authority.addr, calls, nonce, validAfter, validUntil, chainId, signature)
        );
    }

    function _signature(
        address routerAddress,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private returns (bytes memory) {
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.swapAuthorizationDigest,
                (
                    authority.addr,
                    routerAddress,
                    inputToken,
                    outputToken,
                    amountIn,
                    amountOutMin,
                    nonce,
                    validAfter,
                    validUntil,
                    chainId
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, abi.decode(digestResult, (bytes32)));
        return abi.encodePacked(r, s, v);
    }

    function _readNonce() private returns (uint256) {
        return abi.decode(_call(authority.addr, abi.encodeCall(VerbExecutor.currentNonce, ())), (uint256));
    }

    function _call(address target, bytes memory data) private returns (bytes memory result) {
        (bool success, bytes memory returnData) = target.call(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
        return returnData;
    }
}
