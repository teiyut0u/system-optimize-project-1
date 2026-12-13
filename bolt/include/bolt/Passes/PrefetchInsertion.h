//===- bolt/Passes/PrefetchInsertion.h --------------------------*- C++ -*-===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Profile-guided insertion of software data prefetches for indirect (gather)
// loads in hot loops.
//
//===----------------------------------------------------------------------===//

#ifndef BOLT_PASSES_PREFETCH_INSERTION_H
#define BOLT_PASSES_PREFETCH_INSERTION_H

#include "bolt/Passes/BinaryPasses.h"

namespace llvm {
namespace bolt {

class BinaryLoop;

/// This pass inserts software data prefetch instructions (PREFETCHT0 on X86)
/// for "gather" loads, i.e. loads whose address is computed from a value that
/// itself was loaded from memory within the same loop. The classical example
/// is an indexed access in a loop:
///
///   for (i = 0; i < n; ++i) {
///     j = index[i];        // source load, address depends on the induction
///     sum += data[j];      // gather load, random address
///   }
///
/// The addresses accessed by the gather load are not predictable by hardware
/// prefetchers. The pass issues a prefetch for iteration i + D while executing
/// iteration i by duplicating the address computation of the source load with
/// the induction variable advanced by D * step. The duplicated load is bounded
/// by the loop's own upper bound (the limit from the loop exit test), which
/// makes it safe to execute within the loop body. Prefetches are hints and
/// cannot fault.
///
/// All loops of a function are considered, including loops nested inside other
/// loops, and a basic block may contain several source loads. A gather access
/// is any access whose variable address register is the value produced by the
/// source load, either used directly or materialized by an LEA. Source loads
/// of the same block that share the induction variable, the step and the loop
/// bound reuse a single advanced index.
///
/// The transformation is deliberately conservative: it only fires when the
/// loop has a single, simple induction variable with a compile-time step, an
/// invertible upper bound test, and scratch registers that are free at the
/// insertion point.
class PrefetchInsertion : public BinaryFunctionPass {
public:
  explicit PrefetchInsertion(const cl::opt<bool> &PrintPass)
      : BinaryFunctionPass(PrintPass) {}

  const char *getName() const override { return "prefetch-insertion"; }
  bool shouldPrint(const BinaryFunction &BF) const override {
    return BinaryFunctionPass::shouldPrint(BF) && Modified.count(&BF) > 0;
  }
  Error runOnFunctions(BinaryContext &BC) override;

private:
  /// Functions modified by the pass (for -print-prefetch).
  DenseSet<const BinaryFunction *> Modified;

  /// Insert prefetches in one function. Return the number of inserted
  /// prefetch instructions.
  unsigned runOnFunction(BinaryFunction &BF, class RegAnalysis &RA);
};

} // namespace bolt
} // namespace llvm

#endif
