// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity 0.8.28;

import {AaveAdapter, TokenAmountLib} from "vault-contracts/applications/aave/AaveAdapter.sol";
import {VenueManager} from "./VenueManager.sol";
import {Types} from "./lib/Types.sol";
import {
    AaveAdapterLiquidationPreview,
    ISpoke
} from "vault-contracts/applications/aave/AaveAdapterLiquidationPreview.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BTCVaultSwap} from "vault-contracts/applications/aave/llps/BTCVaultSwap/BTCVaultSwap.sol";

/// @notice Executor-operated bot that liquidates an Aave v4 position, funding the debt repayment with flash
///         liquidity and selling the seized WBTC collateral back into the borrowed assets.
/// @dev    The liquidation runs as a state machine (`Types.LiquidationIteration`) rather than a flat sequence,
///         because every flash venue hands control back through a callback. Each phase re-enters the router via
///         `VenueManager._resumeAfterCallback`, so the whole flow happens inside the outermost `liquidate` call:
///
///         Setup     -> for each flash venue that needs it (e.g. unlocking the UniswapV4 pool manager) and whose
///                      token the liquidation pays in, one nested callback per venue.
///         FlashLoan -> for each flash venue whose token is owed, borrow it; each borrow nests another callback.
///         LiquidationAndSwap -> innermost frame: repay the borrower's debt through the Aave adapter, receive WBTC
///                      collateral, then swap WBTC back to the borrowed tokens via the supplied dex-aggregator calls.
///
///         As the stack unwinds, each venue pulls its own repayment back out of this contract (see `VenueManager`).
///         Whatever WBTC is left once every venue is repaid is the profit, and all reserve balances are swept to
///         `owner`.
///
///         WBTC here is the token the LLP calls exitBTC: the token liquidators are paid in and fairness payments are
///         made in.
contract LiquidationRouter is VenueManager {
    using SafeERC20 for IERC20;

    /// @dev Sentinel value for `LiquidationData.minWbtcProfit`. When set, the liquidation is forced to revert with
    ///      `BelovedError` at the point where the swap amounts are known. This is a simulation-only path: it is how
    ///      an off-chain caller reads back the WBTC balance and the outstanding venue debts in order to build the
    ///      `swapDatas` dex-aggregator calls for the real transaction. Never use it on-chain.
    uint256 private constant MIN_PROFIT_REVERT_TAG = type(uint256).max;

    /// @notice Recipient of all swept proceeds. Funds already swept here are out of the executor's reach,
    ///         but the executor controls each liquidation's swap calls and can redirect that liquidation's
    ///         profit, so `executor` must be trusted with the proceeds of every liquidation it runs.
    address public immutable owner;
    /// @notice The only address allowed to run a liquidation.
    address public immutable executor;
    /// @notice `AaveAdapterLiquidationPreview` used to estimate the debt to cover and the fairness payment.
    address public immutable lens;
    /// @notice Aave v4 adapter through which the liquidation is executed.
    address public immutable aaveAdapter;
    /// @notice Aave v4 spoke, the source of the reserve tokens.
    address public immutable spoke;
    /// @notice Reserve id of the BTC vault token in the spoke.
    uint256 public immutable vaultBtcReserveId;
    /// @notice LLP contract that converts the seized BTC vault collateral into WBTC during liquidation.
    address public immutable btcVaultSwap;
    /// @notice WBTC, the LLP's exitBTC: the token the collateral is realised in and profit is measured in.
    address public immutable wbtc;

    /// @notice Thrown on purpose by the `MIN_PROFIT_REVERT_TAG` simulation path, to surface the amounts an off-chain
    ///         caller needs to build the dex-aggregator swap calldata.
    /// @param netWbtcBeforePayment WBTC held by this contract after the liquidation but before the venues are repaid.
    /// @param debts Every outstanding flash-venue debt (token, venue, amount) that the swaps must cover.
    error BelovedError(uint256 netWbtcBeforePayment, Types.VenueDebt[] debts);

    /// @notice Restricts a function to `executor`.
    modifier auth() {
        require(msg.sender == executor, "LiquidationRouter: Unauthorized");
        _;
    }

    /// @param _owner The address that receives the proceeds.
    /// @param _executor The address allowed to liquidate.
    /// @param _lens The `AaveAdapterLiquidationPreview`; the adapter, spoke and BTC reserve id are read from it.
    /// @param _btcVaultSwap The LLP used to realise seized BTC vault collateral as WBTC.
    constructor(address _owner, address _executor, address _lens, address _btcVaultSwap) {
        require(_owner != address(0), "LiquidationRouter: Invalid owner address");
        require(_executor != address(0), "LiquidationRouter: Invalid executor address");
        owner = _owner;
        executor = _executor;
        lens = _lens;
        aaveAdapter = AaveAdapterLiquidationPreview(_lens).adapter();
        spoke = AaveAdapterLiquidationPreview(_lens).spoke();
        vaultBtcReserveId = AaveAdapterLiquidationPreview(_lens).vaultBtcReserveId();
        btcVaultSwap = _btcVaultSwap;
        wbtc = address(BTCVaultSwap(_btcVaultSwap).EXIT_BTC());
    }

    /// @notice Liquidates a borrower and sweeps every reserve balance held by this contract to `owner`.
    /// @dev Entrypoint of the state machine described on the contract. Reverts unless this liquidation *increased* the
    ///      router's WBTC balance by at least `liquidationData.minWbtcProfit` once all flash venues are repaid, so a
    ///      liquidation that turns out unprofitable costs only gas.
    ///
    ///      Measured as a delta, not as the closing balance, because the two differ by whatever WBTC the router already
    ///      held. This contract is empty between liquidations — the sweep below sees to that — but nothing stops anyone
    ///      transferring WBTC to it, and against a closing balance such a transfer silently pays for the floor: the
    ///      guard would pass on a liquidation that earned nothing. The off-chain caller already nets its own baseline
    ///      out of the quote it derives the floor from, so the delta is also what `minWbtcProfit` has always meant.
    /// @param liquidationData The borrower to liquidate and the minimum acceptable WBTC profit.
    /// @param flashDatas The flash venues to borrow from, one per token the liquidation pays in. The
    ///        order matters: venues are set up and drawn in this order, and repaid in reverse as the callbacks unwind.
    /// @param swapDatas Dex-aggregator calls executed at the innermost frame to swap the seized WBTC back into the
    ///        borrowed tokens. Built off-chain, typically from a `MIN_PROFIT_REVERT_TAG` simulation.
    ///
    ///        Each entry is executed as-is, with this contract as `msg.sender` and an unlimited WBTC allowance
    ///        granted to its target — so whoever chooses the pair chooses what this router does with its own
    ///        balances. A target that is a token turns the calldata into a `transfer` or `approve` made by the
    ///        router, and `minWbtcProfit` does not bound that: it bounds what the liquidation nets, not what the
    ///        call may do. The trust boundary is the source of this calldata, not only the `auth` address passing
    ///        it in. See `SPEC.md`, "Phase 3".
    /// @return wbtcProfit The WBTC this liquidation earned, once every flash venue has been repaid.
    function liquidate(
        Types.LiquidationData memory liquidationData,
        Types.FlashData[] memory flashDatas,
        Types.SwapData[] memory swapDatas
    ) external auth returns (uint256 wbtcProfit) {
        require(liquidationData.borrower != address(0), "LiquidationRouter: Invalid borrower address");
        require(flashDatas.length > 0, "LiquidationRouter: No flash data provided");

        // Before anything is borrowed, liquidated or swapped: the only moment this reads as WBTC that is not ours to
        // count. Every later inflow — the flash draw, the seized collateral — belongs to the liquidation.
        uint256 wbtcBefore = IERC20(wbtc).balanceOf(address(this));

        (uint256 debtReserveId, uint256 debtToCover, uint256 exitBtcFee, uint256 wbtcPayment) =
            _estLiquidationPayment(liquidationData.borrower);

        Types.LiquidationIteration memory iteration = Types.LiquidationIteration({
            phase: Types.LiquidationPhase.Setup,
            i: 0,
            liquidationData: liquidationData,
            flashDatas: flashDatas,
            swapDatas: swapDatas,
            debtReserveId: debtReserveId,
            debtToCover: debtToCover,
            wbtcPayment: wbtcPayment,
            exitBtcFee: exitBtcFee,
            debtToken: ISpoke(spoke).getReserve(debtReserveId).underlying
        });

        _iterateLiquidation(iteration);
        _clearVenueDebts();

        uint256 wbtcAfter = IERC20(wbtc).balanceOf(address(this));
        // Stated as an addition rather than `wbtcAfter - wbtcBefore >= floor`: a liquidation that ends up losing WBTC
        // is an ordinary outcome and must give the message below, not an arithmetic panic. The first clause keeps a
        // floor near `type(uint256).max` from overflowing into that same panic.
        require(
            liquidationData.minWbtcProfit <= type(uint256).max - wbtcBefore
                && wbtcAfter >= wbtcBefore + liquidationData.minWbtcProfit,
            "LiquidationRouter: Insufficient WBTC profit"
        );
        wbtcProfit = wbtcAfter - wbtcBefore;
        _transferAllReservesOut();
    }

    /// @inheritdoc VenueManager
    /// @dev The forwarded data is the ABI-encoded iteration state, which is how the router picks up where it left off
    ///      inside a venue callback.
    function _resumeAfterCallback(bytes memory data) internal virtual override {
        Types.LiquidationIteration memory iteration = abi.decode(data, (Types.LiquidationIteration));
        _iterateLiquidation(iteration);
    }

    /// @notice Runs one step of the liquidation state machine.
    /// @dev Setup and FlashLoan steps re-enter this function from inside a venue callback, so the call stack grows one
    ///      frame per venue. The final step liquidates and then swaps the seized WBTC; it is the innermost frame, and
    ///      everything after it happens as the stack unwinds.
    function _iterateLiquidation(Types.LiquidationIteration memory iteration) internal virtual {
        if (iteration.phase == Types.LiquidationPhase.Setup) {
            _executeSingleSetupPhase(iteration);
            return;
        }

        if (iteration.phase == Types.LiquidationPhase.FlashLoan) {
            _executeSingleFlashLoanPhase(iteration);
            return;
        }

        _executeLiquidationPhase(iteration);

        if (iteration.liquidationData.minWbtcProfit == MIN_PROFIT_REVERT_TAG) {
            revert BelovedError(IERC20(wbtc).balanceOf(address(this)), _getAllDebts());
        }

        // Unvalidated by design: the caller supplies both the target and its calldata, and this executes them with
        // the router as `msg.sender`. The revoke below clears the allowance granted here and nothing else — an
        // approval the calldata caused the router to make belongs to a different (token, spender) pair and outlives
        // this transaction. See the `swapDatas` param docs.
        for (uint256 i = 0; i < iteration.swapDatas.length; i++) {
            IERC20(wbtc).forceApprove(iteration.swapDatas[i].dexAggRouter, type(uint256).max);
            (bool success, bytes memory err) = iteration.swapDatas[i].dexAggRouter.call(iteration.swapDatas[i].callData);

            if (!success) {
                assembly {
                    revert(add(err, 0x20), mload(err))
                }
            }

            IERC20(wbtc).forceApprove(iteration.swapDatas[i].dexAggRouter, 0);
        }
    }

    // ---------------------- PHASE IMPLEMENTATION ----------------------

    /// @notice Setup phase: prepares venue `iteration.i`, if that venue needs it.
    /// @dev Venues that need no setup, and venues whose token the liquidation does not pay in, are skipped without a
    ///      callback; the FlashLoan phase skips the latter too. The rest continue the state machine from inside their
    ///      setup callback.
    function _executeSingleSetupPhase(Types.LiquidationIteration memory iteration) internal virtual {
        Types.FlashData memory flashData = iteration.flashDatas[iteration.i];
        (Types.VenueType venueType, address venueAddress) = (flashData.venueType, flashData.venueAddress);
        if (_paymentIn(iteration, flashData.token) == 0 || !_venueRequiresSetup(venueType, venueAddress)) {
            _iterateLiquidation(_toNextIteration(iteration));
            return;
        }
        _setUpSwapVenue(venueAddress, abi.encode(_toNextIteration(iteration)));
    }

    /// @notice FlashLoan phase: borrows venue `iteration.i`'s token in the amount the liquidation pays in it.
    /// @dev See `_paymentIn` for the amount. A venue whose token is not owed anything is skipped rather than
    ///      flash-borrowed for zero.
    function _executeSingleFlashLoanPhase(Types.LiquidationIteration memory iteration) internal virtual {
        uint256 amount = _paymentIn(iteration, iteration.flashDatas[iteration.i].token);

        if (amount == 0) {
            _iterateLiquidation(_toNextIteration(iteration));
            return;
        }

        Types.FlashData memory flashData = iteration.flashDatas[iteration.i];
        _flashLoan(flashData, amount, abi.encode(_toNextIteration(iteration)));
    }

    /// @notice LiquidationAndSwap phase: repays the borrower's debt through the Aave adapter and seizes the
    ///         collateral as WBTC.
    /// @dev Runs with every flash loan already drawn, so this contract holds the tokens the adapter pulls. Approvals
    ///      are granted for exactly the payment amounts and revoked immediately after.
    function _executeLiquidationPhase(Types.LiquidationIteration memory iteration) internal virtual {
        address debtToken = iteration.debtToken;
        _approveForAdapter(iteration, debtToken);

        // The cap is the fairness payment plus the liquidation fee: what the preview quoted and exactly what the
        // approval above grants, so a payment that grew between the estimate and this frame is refused by the
        // adapter rather than paid out of whatever else the router is holding mid-liquidation.
        AaveAdapter(aaveAdapter)
            .liquidateWithLLP(
                iteration.liquidationData.borrower,
                btcVaultSwap,
                iteration.debtReserveId,
                iteration.debtToCover,
                iteration.wbtcPayment + iteration.exitBtcFee,
                new TokenAmountLib.TokenAmount[](0)
            );

        _revokeApprovalForAdapter(debtToken);
    }

    /// @notice Advances the state machine: next venue within the current phase, or the first venue of the next phase.
    /// @dev Mutates and returns the same memory struct. Asserts on the LiquidationAndSwap phase, which is terminal.
    function _toNextIteration(Types.LiquidationIteration memory iteration)
        internal
        pure
        returns (Types.LiquidationIteration memory)
    {
        if (iteration.phase == Types.LiquidationPhase.Setup) {
            if (iteration.i == iteration.flashDatas.length - 1) {
                iteration.phase = Types.LiquidationPhase.FlashLoan;
                iteration.i = 0;
            } else {
                iteration.i++;
            }
        } else if (iteration.phase == Types.LiquidationPhase.FlashLoan) {
            if (iteration.i == iteration.flashDatas.length - 1) {
                iteration.phase = Types.LiquidationPhase.LiquidationAndSwap;
                iteration.i = 0;
            } else {
                iteration.i++;
            }
        } else {
            assert(false);
        }
        return iteration;
    }

    // ---------------------- ESTIMATE LIQUIDATION PAYMENT ----------------------

    /// @notice Asks the preview what it costs to liquidate `borrower`.
    /// @dev The adapter pulls the liquidation fee from the router after the LLP pays out, so the fee is approved and
    ///      capped but never flash-borrowed.
    /// @param borrower The account being liquidated.
    /// @return debtReserveId The spoke reserve the borrower owes.
    /// @return debtToCover The amount of that reserve's token the liquidation repays.
    /// @return exitBtcFee The WBTC liquidation fee the adapter pulls from the router.
    /// @return wbtcPayment The WBTC fairness payment owed to the borrower.
    function _estLiquidationPayment(address borrower)
        internal
        view
        returns (uint256 debtReserveId, uint256 debtToCover, uint256 exitBtcFee, uint256 wbtcPayment)
    {
        (debtReserveId, debtToCover, exitBtcFee, wbtcPayment,,) = AaveAdapterLiquidationPreview(lens)
            .estimateLiquidation(AaveAdapter(aaveAdapter).getPosition(borrower).proxyContract);
    }

    // ---------------------- ERC20 Handlers ----------------------

    /// @notice Sweeps this contract's balance of every reserve token to `owner`. Called once the venues are repaid,
    ///         so anything left is profit or swap dust.
    /// @dev Every reserve, not only the debt token and WBTC: a `swapDatas` route can leave dust in any token it
    ///      passes through.
    function _transferAllReservesOut() internal {
        ISpoke reserves = ISpoke(spoke);
        uint256 reserveCount = reserves.getReserveCount();
        for (uint256 i = 0; i < reserveCount; i++) {
            address token = reserves.getReserve(i).underlying;
            uint256 balance = IERC20(token).balanceOf(address(this));
            if (balance > 0) {
                IERC20(token).safeTransfer(owner, balance);
            }
        }
    }

    /// @notice Approves the Aave adapter to pull exactly the debt repayment, the WBTC fairness payment and the WBTC
    ///         liquidation fee.
    /// @dev The debt token can be WBTC itself, and an approval replaces an allowance rather than adding to it, so a
    ///      shared token is approved once, for the sum.
    function _approveForAdapter(Types.LiquidationIteration memory iteration, address debtToken) internal {
        uint256 wbtcAllowance = iteration.wbtcPayment + iteration.exitBtcFee;
        if (debtToken == wbtc) {
            IERC20(wbtc).forceApprove(aaveAdapter, iteration.debtToCover + wbtcAllowance);
        } else {
            IERC20(debtToken).forceApprove(aaveAdapter, iteration.debtToCover);
            if (wbtcAllowance > 0) {
                IERC20(wbtc).forceApprove(aaveAdapter, wbtcAllowance);
            }
        }
    }

    /// @notice Drops the adapter's allowance on the debt token and WBTC back to zero, so no approval outlives the call.
    function _revokeApprovalForAdapter(address debtToken) internal {
        IERC20(debtToken).forceApprove(aaveAdapter, 0);
        if (debtToken != wbtc) {
            IERC20(wbtc).forceApprove(aaveAdapter, 0);
        }
    }

    // ---------------------- MULTICALL ----------------------

    /// @notice Batches several calls to this contract into one transaction.
    /// @dev `delegatecall` to self, so `msg.sender` is preserved and the `auth` gate on `liquidate` still applies —
    ///      this function is deliberately not gated itself. Typical use is trying several candidate liquidations with
    ///      `requireSuccess == false`, letting the ones that lost the race fail without reverting the batch.
    /// @param data The calls to make, each ABI-encoded as if calling this contract directly.
    /// @param requireSuccess If true, the first failing call reverts the whole batch with its revert reason.
    /// @return successes Whether each call succeeded.
    /// @return results The raw return (or revert) data of each call.
    function multicall(bytes[] calldata data, bool requireSuccess)
        external
        returns (bool[] memory successes, bytes[] memory results)
    {
        results = new bytes[](data.length);
        successes = new bool[](data.length);
        for (uint256 i = 0; i < data.length; i++) {
            (successes[i], results[i]) = address(this).delegatecall(data[i]);
            if (requireSuccess && !successes[i]) {
                revert(string(results[i]));
            }
        }
    }

    // ---------------------- MISC ----------------------

    /// @notice How much of `token` the liquidation pays: the debt to cover when `token` is the debt token, plus the
    ///         fairness payment when `token` is WBTC. Both apply when the borrower owes WBTC.
    function _paymentIn(Types.LiquidationIteration memory iteration, address token) internal view returns (uint256) {
        return (token == iteration.debtToken ? iteration.debtToCover : 0) + (token == wbtc ? iteration.wbtcPayment : 0);
    }
}
