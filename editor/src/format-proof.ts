import type { Command, Transaction } from "prosemirror-state";

export type FormatProof = (transaction: Transaction) => boolean;

export function withFormatProof(command: Command, prove?: FormatProof): Command {
  if (!prove) return command;
  return (state, dispatch, view) => {
    let applicable = false;
    command(state, transaction => {
      if (!prove(transaction)) return;
      applicable = true;
      dispatch?.(transaction);
    }, view);
    return applicable;
  };
}
