import { erc20Abi, vaultSwapAbi } from "@repo/abis";
import { decodeMultiSend } from "@repo/execution";
import { type Abi, type Address, type Hex, decodeFunctionData, getAbiItem } from "viem";

/** One call inside a MultiSend batch, decoded for an operator to review before signing. */
export interface BatchCallView {
  operation: number;
  to: Address;
  value: string;
  /** `null` when the selector matches none of the ABIs the bot batches. */
  function: string | null;
  /** Named arguments, with integers as decimal strings. */
  args?: Record<string, string>;
  /** Raw calldata, shown only when the function is unknown. */
  data?: Hex;
}

// Every call the bot puts in a batch comes from these ABIs. Anything else shows as raw calldata.
const KNOWN_ABIS: readonly Abi[] = [erc20Abi, vaultSwapAbi];

/** Decode `multiSend` calldata into its calls, naming each function and argument it recognizes. */
export function decodeBatch(calldata: Hex): BatchCallView[] {
  return decodeMultiSend(calldata).map((entry) => {
    const base = { operation: entry.operation, to: entry.to, value: entry.value.toString() };
    for (const abi of KNOWN_ABIS) {
      const decoded = tryDecode(abi, entry.data);
      if (decoded) return { ...base, ...decoded };
    }
    return { ...base, function: null, data: entry.data };
  });
}

function tryDecode(abi: Abi, data: Hex): Pick<BatchCallView, "function" | "args"> | undefined {
  let decoded: { functionName: string; args?: readonly unknown[] };
  try {
    decoded = decodeFunctionData({ abi, data });
  } catch {
    return undefined;
  }
  const item = getAbiItem({ abi, name: decoded.functionName });
  const inputs = item && "inputs" in item ? item.inputs : [];
  const args: Record<string, string> = {};
  (decoded.args ?? []).forEach((value, i) => {
    args[inputs[i]?.name || `arg${i}`] = String(value);
  });
  return { function: decoded.functionName, args };
}
