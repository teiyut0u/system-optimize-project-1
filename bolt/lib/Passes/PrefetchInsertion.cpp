//===- bolt/Passes/PrefetchInsertion.cpp ----------------------------------===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Profile-guided insertion of software data prefetches for gather loads.
//
//===----------------------------------------------------------------------===//

#include "bolt/Passes/PrefetchInsertion.h"
#include "bolt/Core/BinaryData.h"
#include "bolt/Core/BinaryFunctionCallGraph.h"
#include "bolt/Core/BinaryLoop.h"
#include "bolt/Core/MCPlusBuilder.h"
#include "bolt/Passes/DataflowInfoManager.h"
#include "bolt/Passes/RegAnalysis.h"
#include "bolt/Utils/CommandLineOpts.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/Support/CommandLine.h"

#define DEBUG_TYPE "prefetch"

using namespace llvm;
using namespace bolt;

namespace opts {

extern cl::OptionCategory BoltOptCategory;
extern cl::opt<unsigned> Verbosity;

cl::opt<bool>
    PrintPrefetch("print-prefetch",
                  cl::desc("print functions after prefetch insertion"),
                  cl::Hidden, cl::cat(BoltOptCategory));

cl::opt<PrefetchInsertionKind> PrefetchInsertionMode(
    "prefetch-insertion",
    cl::desc("insert software data prefetches for gather loads in hot loops"),
    cl::init(PF_None), cl::cat(BoltOptCategory),
    cl::values(
        clEnumValN(PF_None, "none", "do not insert prefetches"),
        clEnumValN(PF_Hot, "hot",
                   "insert prefetches in hot loops selected by the branch "
                   "profile"),
        clEnumValN(
            PF_Profile, "profile",
            "insert prefetches only for gather loads that were "
            "observed in the memory profile (see --parse-mem-profile)")));

static cl::opt<unsigned>
    PrefetchDistance("prefetch-distance",
                     cl::desc("number of loop iterations to prefetch ahead"),
                     cl::init(8), cl::cat(BoltOptCategory));

static cl::opt<unsigned> PrefetchMinCount(
    "prefetch-min-count",
    cl::desc("minimum loop back-edge execution count to consider the loop hot"),
    cl::init(1000), cl::cat(BoltOptCategory));

static cl::opt<unsigned> PrefetchMinMemCount(
    "prefetch-min-mem-count",
    cl::desc("minimum memory profile sample count for a gather load to be "
             "considered in 'profile' mode"),
    cl::init(1), cl::cat(BoltOptCategory));

static cl::opt<unsigned> PrefetchMaxPerSource(
    "prefetch-max-per-source",
    cl::desc("maximum number of prefetches inserted per source load"),
    cl::init(2), cl::cat(BoltOptCategory));

static cl::opt<unsigned> PrefetchMaxPerBlock(
    "prefetch-max-per-block",
    cl::desc("maximum number of source loads handled per basic block"),
    cl::init(4), cl::cat(BoltOptCategory));

static cl::opt<unsigned> PrefetchMaxPerFunction(
    "prefetch-max-per-function",
    cl::desc("maximum number of prefetches inserted per function"), cl::init(8),
    cl::cat(BoltOptCategory));

static cl::opt<bool> PrefetchNestedLoops(
    "prefetch-nested-loops",
    cl::desc("also consider loops nested inside other loops (the inner loops "
             "usually contain the actual memory accesses)"),
    cl::init(true), cl::cat(BoltOptCategory));

static cl::opt<bool> PrefetchIndirectIndex(
    "prefetch-indirect-index",
    cl::desc("prefetch accesses whose address register is materialized by an "
             "LEA from the value of the source load"),
    cl::init(true), cl::cat(BoltOptCategory));

} // namespace opts

namespace llvm {
namespace bolt {

namespace {

/// Description of the upper bound of an induction variable.
struct InductionBound {
  MCPhysReg Reg{0};
  int64_t Imm{0};
  bool IsImm{false};
  bool IsStrict{true};
};

/// Information about a simple induction variable of a loop.
struct InductionInfo {
  MCPhysReg Reg{0};
  int64_t Step{0};
};

/// A memory access whose address depends on the value produced by a source
/// load. \p Template is the instruction whose memory operand encodes the
/// address expression: either the access itself (the loaded value is used
/// directly as the variable part of the address) or an LEA that materialized
/// the address register.
struct GatherAccess {
  const MCInst *Template{nullptr};
  const MCInst *Access{nullptr};
  const BinaryBasicBlock *BB{nullptr};
};

/// The advanced induction variable computed for a basic block. Source loads
/// that share the same induction variable, step and loop bound reuse it
/// instead of recomputing (and re-clamping) it.
struct SharedIndex {
  MCPhysReg IVReg{0};
  MCPhysReg BoundReg{0};
  int64_t BoundImm{0};
  int64_t Step{0};
  bool BoundIsImm{false};
  /// Register holding IV + PrefetchDistance * Step.
  MCPhysReg IndexReg{0};
  /// Position of the source load the index was computed for.
  unsigned SrcPos{0};
};

/// Return true if \p Inst is a plain memory load with a register destination
/// and set \p Dst to the destination register.
bool isPlainLoad(BinaryContext &BC, const MCInst &Inst, MCPhysReg &Dst) {
  const MCInstrDesc &Desc = BC.MII->get(Inst.getOpcode());
  if (!Desc.mayLoad() || Desc.mayStore())
    return false;
  if (MCPlus::getNumPrimeOperands(Inst) < 2 || !Inst.getOperand(0).isReg())
    return false;
  Dst = Inst.getOperand(0).getReg();
  if (!Dst)
    return false;
  // Restrict to MOV-style loads so that operand 0 is the only output.
  return BC.MII->getName(Inst.getOpcode()).starts_with("MOV");
}

/// Return true if \p Reg may have been written by \p Inst.
bool isWrittenBy(BinaryContext &BC, const MCInst &Inst, MCPhysReg Reg) {
  return BC.MIB->hasDefOfPhysReg(Inst, Reg);
}

/// Overwrite \p LoopWritten with the set of registers written by any
/// instruction of \p Loop. The loops of a function are unrelated: the result
/// must not accumulate the registers of the loops planned before.
void computeLoopWrittenRegs(BinaryContext &BC, BinaryLoop &Loop,
                            BitVector &LoopWritten) {
  BitVector Written(BC.MRI->getNumRegs(), false);
  LoopWritten.reset();
  for (BinaryBasicBlock *BB : Loop.blocks()) {
    for (const MCInst &Inst : *BB) {
      Written.reset();
      BC.MIB->getWrittenRegs(Inst, Written);
      LoopWritten |= Written;
    }
  }
}

/// Return true if \p Reg is invariant within \p Loop.
bool isLoopInvariant(BinaryContext &BC, MCPhysReg Reg,
                     const BitVector &LoopWritten) {
  if (!Reg || Reg == BC.MRI->getProgramCounter())
    return true;
  const BitVector &Aliases = BC.MIB->getAliases(Reg);
  return !LoopWritten.anyCommon(Aliases);
}

/// Return true if a load into \p ValReg produces the value that the address
/// register \p AddrReg holds. Besides the trivial case of both being the same
/// register, this covers a 32-bit load into a sub-register of a 64-bit address
/// register: a 32-bit load zero-extends, so the address register holds exactly
/// the loaded value. Smaller sub-registers (8/16 bits) are rejected because
/// they leave the upper bits of the address register untouched.
bool isSameValue(BinaryContext &BC, MCPhysReg AddrReg, MCPhysReg ValReg) {
  if (AddrReg == ValReg)
    return true;
  if (BC.MIB->getRegSize(ValReg) != 4)
    return false;
  return BC.MIB->getAliases(AddrReg).test(ValReg);
}

/// Return true if \p Inst accesses memory through an address expression in
/// which \p Reg is the only variable part and that can be re-issued with a
/// different value of \p Reg. This is the case when \p Reg is the (scaled)
/// index register, or when it is the base register and there is no index
/// register. Note that MCPlusBuilder::createPrefetchFromLoad() rewrites the
/// index register if present and the base register otherwise, hence the
/// restriction on the base form.
bool matchVariableOperand(BinaryContext &BC, const MCInst &Inst, MCPhysReg Reg,
                          const BitVector &LoopWritten) {
  const std::optional<MCPlusBuilder::X86MemOperand> MO =
      BC.MIB->evaluateX86MemoryOperand(Inst);
  if (!MO || MO->SegRegNum)
    return false;
  if (isSameValue(BC, MO->IndexRegNum, Reg))
    return isLoopInvariant(BC, MO->BaseRegNum, LoopWritten);
  if (isSameValue(BC, MO->BaseRegNum, Reg) && !MO->IndexRegNum)
    return true;
  return false;
}

/// Return the general purpose registers that are dead at \p LiveIn and can be
/// used as scratch registers, in increasing register order.
SmallVector<MCPhysReg, 8> getScratchRegs(BinaryContext &BC,
                                         const BitVector &LiveIn) {
  BitVector GPRegs(BC.MRI->getNumRegs(), false);
  BC.MIB->getGPRegs(GPRegs, /*IncludeAlias=*/false);
  BitVector Dead = LiveIn;
  Dead.flip();
  Dead &= GPRegs;
  // Registers like RBP are deliberately not used: they may be reserved by the
  // frame or by CFI that the dataflow analysis does not model.
  BC.MIB->removeNonScavengeableRegs(Dead);
  SmallVector<MCPhysReg, 8> Regs;
  for (MCPhysReg Reg : Dead.set_bits())
    Regs.push_back(Reg);
  return Regs;
}

/// Return true if any instruction of \p BB in the range (\p From, \p To) may
/// write \p Reg.
bool hasDefBetween(BinaryContext &BC, BinaryBasicBlock &BB, unsigned From,
                   unsigned To, MCPhysReg Reg) {
  for (unsigned I = From + 1; I < To; ++I)
    if (isWrittenBy(BC, BB.getInstructionAtIndex(I), Reg))
      return true;
  return false;
}

/// If \p Access loads from an address register that was materialized by an LEA
/// earlier in \p BB and the LEA depends on \p Reg, return the LEA. The memory
/// operand of the LEA then describes the full address expression and can be
/// used as a prefetch template.
const MCInst *findAddressMaterializer(BinaryContext &BC, BinaryBasicBlock &BB,
                                      const MCInst &Access, MCPhysReg Reg,
                                      const BitVector &LoopWritten) {
  const std::optional<MCPlusBuilder::X86MemOperand> MO =
      BC.MIB->evaluateX86MemoryOperand(Access);
  if (!MO || MO->SegRegNum || MO->DispImm != 0 || MO->DispExpr)
    return nullptr;
  // Only the plain `mov (%tmp), %dst` form: the whole address is in %tmp.
  if (MO->IndexRegNum || !MO->BaseRegNum)
    return nullptr;
  const MCPhysReg AddrReg = MO->BaseRegNum;
  if (isSameValue(BC, AddrReg, Reg) || AddrReg == BC.MRI->getProgramCounter())
    return nullptr;

  // Find the last definition of the address register before the access.
  const MCInst *Def = nullptr;
  for (const MCInst &Cur : BB) {
    if (&Cur == &Access)
      break;
    if (isWrittenBy(BC, Cur, AddrReg))
      Def = &Cur;
  }
  if (!Def)
    return nullptr;
  if (!BC.MII->getName(Def->getOpcode()).starts_with("LEA"))
    return nullptr;
  if (MCPlus::getNumPrimeOperands(*Def) < 2 || !Def->getOperand(0).isReg() ||
      Def->getOperand(0).getReg() != AddrReg)
    return nullptr;
  if (!matchVariableOperand(BC, *Def, Reg, LoopWritten))
    return nullptr;
  return Def;
}

/// Identify the induction variable among the registers used by the memory
/// operand of \p Src. The other register of the operand has to be loop
/// invariant. Return false if no suitable induction variable is found.
bool findInductionVariable(
    BinaryContext &BC, BinaryLoop &Loop, const MCInst &Src,
    const BitVector &LoopWritten, InductionInfo &II,
    SmallVectorImpl<std::pair<const MCInst *, BinaryBasicBlock *>> &Writers) {
  const std::optional<MCPlusBuilder::X86MemOperand> MO =
      BC.MIB->evaluateX86MemoryOperand(Src);
  if (!MO)
    return false;

  // Prefer the index register, then the base register.
  for (MCPhysReg Candidate : {MO->IndexRegNum, MO->BaseRegNum}) {
    if (!Candidate || Candidate == BC.MRI->getProgramCounter())
      continue;
    const MCPhysReg Other =
        (Candidate == MO->IndexRegNum) ? MO->BaseRegNum : MO->IndexRegNum;
    if (!isLoopInvariant(BC, Other, LoopWritten))
      continue;
    // The candidate has to be the only variable part of the address so that
    // the address can be recomputed from the advanced induction variable.
    if (Candidate == MO->BaseRegNum && MO->IndexRegNum)
      continue;

    // All writers of the register inside the loop have to be induction
    // updates with the same (positive) step. This permits loops with several
    // increments on different paths (e.g. early exits), while guaranteeing
    // that the register advances by a constant amount per iteration.
    Writers.clear();
    for (BinaryBasicBlock *WBB : Loop.blocks())
      for (const MCInst &Inst : *WBB)
        if (isWrittenBy(BC, Inst, Candidate))
          Writers.emplace_back(&Inst, WBB);
    if (Writers.empty())
      continue;

    int64_t Step = 0;
    bool Ok = true;
    for (auto &WriterEntry : Writers) {
      const MCInst *Writer = WriterEntry.first;
      int64_t WriterStep = 0;
      if (!BC.MIB->getInductionStep(*Writer, Candidate, WriterStep) ||
          WriterStep <= 0) {
        Ok = false;
        break;
      }
      if (Step == 0)
        Step = WriterStep;
      else if (Step != WriterStep) {
        Ok = false;
        break;
      }
    }
    if (!Ok)
      continue;

    II.Reg = Candidate;
    II.Step = Step;
    return true;
  }
  return false;
}

/// Look for the loop exit test that bounds \p IVReg from above. The bound
/// register has to be loop invariant. On success, fill \p Bound and return
/// true.
///
/// Note that the bound is only used to decide whether a prefetched index is
/// still inside the index range of the loop. For that reason the test does not
/// have to dominate the insertion point (the loop can be bottom-tested). We
/// require a single exit test involving the induction variable so that the
/// bound is unambiguous.
bool findLoopBound(BinaryContext &BC, BinaryLoop &Loop, MCPhysReg IVReg,
                   const BitVector &LoopWritten, InductionBound &Bound) {
  bool Found = false;
  for (BinaryBasicBlock *BB : Loop.blocks()) {
    MCInst *Term = BB->getLastNonPseudoInstr();
    if (!Term || !BC.MIB->isConditionalBranch(*Term))
      continue;

    BinaryBasicBlock *TSucc = BB->getConditionalSuccessor(true);
    BinaryBasicBlock *FSucc = BB->getConditionalSuccessor(false);
    if (!TSucc || !FSucc)
      continue;

    // The test has to have exactly one successor inside the loop (the body
    // path) and one outside (the exit path).
    bool ExitsOnTrue;
    if (!Loop.contains(TSucc) && Loop.contains(FSucc))
      ExitsOnTrue = true;
    else if (Loop.contains(TSucc) && !Loop.contains(FSucc))
      ExitsOnTrue = false;
    else
      continue;

    // The compare has to be the non-pseudo instruction immediately preceding
    // the terminator.
    const unsigned TermIdx = static_cast<unsigned>(Term - &*BB->begin());
    const MCInst *Cmp = nullptr;
    for (int I = static_cast<int>(TermIdx) - 1; I >= 0; --I) {
      const MCInst &Cur = BB->getInstructionAtIndex(I);
      if (BC.MIB->isPseudo(Cur))
        continue;
      Cmp = &Cur;
      break;
    }
    if (!Cmp)
      continue;

    MCPhysReg BoundReg = 0;
    int64_t BoundImm = 0;
    bool IsStrict = true;
    if (!BC.MIB->getLoopUpperBound(*Cmp, *Term, IVReg, ExitsOnTrue, BoundReg,
                                   BoundImm, IsStrict))
      continue;

    // The bound has to be loop invariant.
    if (BoundReg && !isLoopInvariant(BC, BoundReg, LoopWritten))
      continue;

    // Reject ambiguous cases: a second exit test with a different bound.
    if (Found) {
      if (Bound.Reg != BoundReg || Bound.Imm != BoundImm ||
          Bound.IsStrict != IsStrict)
        return false;
      continue;
    }
    Bound.Reg = BoundReg;
    Bound.Imm = BoundImm;
    Bound.IsImm = (BoundReg == 0);
    Bound.IsStrict = IsStrict;
    Found = true;
  }
  return Found;
}

/// Return the total number of memory profile samples for \p Inst, or 0 if
/// there is no memory profile attached to it.
uint64_t getMemProfileCount(BinaryContext &BC, const MCInst &Inst) {
  auto Profile = BC.MIB->tryGetAnnotationAs<MemoryAccessProfile>(
      Inst, "MemoryAccessProfile");
  if (!Profile)
    return 0;
  uint64_t Total = 0;
  for (const AddressAccess &Access : Profile->AddressAccessInfo)
    Total += Access.Count;
  return Total;
}

/// Collect all loops of \p LI, including the ones nested inside other loops.
void collectLoops(const BinaryLoopInfo &LI,
                  SmallVectorImpl<BinaryLoop *> &Loops) {
  for (BinaryLoop *Outer : LI) {
    SmallVector<BinaryLoop *, 8> Stack{Outer};
    while (!Stack.empty()) {
      BinaryLoop *L = Stack.pop_back_val();
      Loops.push_back(L);
      for (BinaryLoop *Sub : *L)
        Stack.push_back(Sub);
    }
  }
}

/// Return true if the back-edge profile of \p Loop is good enough.
bool isHotLoop(const BinaryLoop &Loop) {
  if (Loop.TotalBackEdgeCount == BinaryBasicBlock::COUNT_NO_PROFILE)
    return false;
  return Loop.TotalBackEdgeCount >= opts::PrefetchMinCount;
}

/// Collect the loops of \p BF that are worth prefetching into \p Loops,
/// hottest first. Nested loops are included when enabled: the inner ones
/// usually contain the actual memory accesses while their parent loop is
/// executed only a few times.
void collectHotLoops(BinaryFunction &BF, SmallVectorImpl<BinaryLoop *> &Loops) {
  if (opts::PrefetchNestedLoops)
    collectLoops(BF.getLoopInfo(), Loops);
  else
    for (BinaryLoop *L : BF.getLoopInfo())
      Loops.push_back(L);

  llvm::erase_if(Loops, [](const BinaryLoop *L) { return !isHotLoop(*L); });
  llvm::sort(Loops, [](const BinaryLoop *A, const BinaryLoop *B) {
    return A->TotalBackEdgeCount > B->TotalBackEdgeCount;
  });
}

/// Return true if \p BF is a function this pass can handle. Log the reason for
/// rejecting the function in debug builds.
bool isCandidateFunction(const BinaryFunction &BF) {
  if (BF.size() == 0 || !BF.hasValidProfile()) {
    LLVM_DEBUG(dbgs() << "PREFETCH: skip " << BF.getPrintName()
                      << " (no profile or empty)\n");
    return false;
  }
  // Prefetch insertion does not update exception handling metadata.
  if (BF.hasEHRanges())
    return false;
  if (!BF.isSimple()) {
    LLVM_DEBUG(dbgs() << "PREFETCH: skip " << BF.getPrintName()
                      << " (not simple)\n");
    return false;
  }
  return true;
}

/// The instructions inserted for one source load. Plans are collected first and
/// applied at the end: inserting instructions invalidates the program points
/// the liveness analysis is keyed on, so the analysis has to stay untouched
/// while planning.
struct InsertionPlan {
  BinaryBasicBlock *BB{nullptr};
  unsigned SrcPos{0};
  InstructionListType Seq;
  unsigned NumPrefetches{0};
};

/// Registers used by the sequence inserted for one source load. \p IndexReg
/// holds the advanced induction variable, \p ValReg the duplicated value of the
/// source load. Keeping the two apart costs an additional register, but allows
/// the index to be reused by the following source loads of the block.
struct ScratchRegs {
  MCPhysReg IndexReg{0};
  MCPhysReg ValReg{0};
  /// True if \p IndexReg was computed and clamped for an earlier source load of
  /// the same block.
  bool ReuseIndex{false};
};

/// Return true if every writer of the induction variable is either in another
/// block dominated by \p BB or later in \p BB than \p SrcPos. In that case the
/// register still holds the value of the current iteration at the insertion
/// point, as the prefetch distance requires.
bool areUpdatesAfterSource(
    BinaryFunction &BF, BinaryBasicBlock &BB, unsigned SrcPos,
    ArrayRef<std::pair<const MCInst *, BinaryBasicBlock *>> Writers) {
  for (const auto &WriterEntry : Writers) {
    const MCInst *Writer = WriterEntry.first;
    BinaryBasicBlock *WBB = WriterEntry.second;
    if (WBB != &BB) {
      if (!BF.getDomTree().dominates(&BB, WBB))
        return false;
    } else if (static_cast<unsigned>(Writer - &*WBB->begin()) <= SrcPos) {
      return false;
    }
  }
  return true;
}

/// Collect the accesses of \p Loop that use the value loaded by the source load
/// at \p SrcPos as the variable part of their address. Both direct uses of the
/// value and addresses materialized by an LEA are supported. Accesses sharing
/// the same address expression are collapsed, then only the
/// --prefetch-max-per-source hottest ones are returned.
SmallVector<GatherAccess, 4>
collectGathers(BinaryContext &BC, BinaryFunction &BF, BinaryLoop &Loop,
               BinaryBasicBlock &BB, unsigned SrcPos, MCPhysReg SrcDst,
               const BitVector &LoopWritten) {
  SmallVector<GatherAccess, 4> Gathers;
  SmallVector<std::tuple<MCPhysReg, MCPhysReg, int64_t, int64_t>, 4>
      SeenAddresses;
  for (BinaryBasicBlock *GBB : Loop.blocks()) {
    for (MCInst &Inst : *GBB) {
      const MCInstrDesc &Desc = BC.MII->get(Inst.getOpcode());
      if (!Desc.mayLoad() || BC.MIB->isPseudo(Inst))
        continue;
      if (GBB == &BB && static_cast<unsigned>(&Inst - &*GBB->begin()) <= SrcPos)
        continue;
      // The source load has to be executed before the gather access in every
      // iteration, so that the prefetched address corresponds to the value the
      // access will use.
      if (GBB != &BB && !BF.getDomTree().dominates(&BB, GBB))
        continue;
      if (opts::PrefetchInsertionMode == opts::PF_Profile &&
          getMemProfileCount(BC, Inst) < opts::PrefetchMinMemCount)
        continue;

      const MCInst *Template = nullptr;
      if (matchVariableOperand(BC, Inst, SrcDst, LoopWritten)) {
        Template = &Inst;
      } else if (opts::PrefetchIndirectIndex) {
        // The LEA that materializes the address has to be in the same block as
        // the access, but not necessarily in the block of the source load.
        Template = findAddressMaterializer(BC, *GBB, Inst, SrcDst, LoopWritten);
      }
      if (!Template)
        continue;

      // Several accesses can share the same address expression, e.g. when the
      // loaded value is compared to two different arrays. Issue a single
      // prefetch per distinct address.
      const std::optional<MCPlusBuilder::X86MemOperand> TMO =
          BC.MIB->evaluateX86MemoryOperand(*Template);
      if (!TMO)
        continue;
      const bool IdxIsValue = isSameValue(BC, TMO->IndexRegNum, SrcDst);
      const bool BaseIsValue = isSameValue(BC, TMO->BaseRegNum, SrcDst);
      const auto Key =
          std::make_tuple((MCPhysReg)(IdxIsValue ? 0 : TMO->IndexRegNum),
                          (MCPhysReg)(BaseIsValue ? 0 : TMO->BaseRegNum),
                          IdxIsValue ? TMO->ScaleImm : 1, TMO->DispImm);
      if (llvm::is_contained(SeenAddresses, Key))
        continue;
      SeenAddresses.push_back(Key);
      Gathers.push_back({Template, &Inst, GBB});
    }
  }
  // Prefer the hottest gather loads.
  if (Gathers.size() > opts::PrefetchMaxPerSource) {
    llvm::stable_sort(Gathers, [](const GatherAccess &A,
                                  const GatherAccess &B) {
      return A.BB->getKnownExecutionCount() > B.BB->getKnownExecutionCount();
    });
    Gathers.resize(opts::PrefetchMaxPerSource);
  }
  return Gathers;
}

/// Return true if the index computed for an earlier source load of the same
/// block can be reused for the source load at \p SrcPos: it has to be derived
/// from the same induction variable, step and bound, no instruction in between
/// may overwrite it, and it has to be dead after the source load.
bool canReuseSharedIndex(BinaryContext &BC, BinaryBasicBlock &BB,
                         unsigned SrcPos, const SharedIndex &Shared,
                         const InductionInfo &II, const InductionBound &Bound,
                         const BitVector &LiveOut,
                         ArrayRef<MCPhysReg> Scratch) {
  if (Shared.IVReg != II.Reg || Shared.Step != II.Step ||
      Shared.BoundReg != Bound.Reg || Shared.BoundImm != Bound.Imm ||
      Shared.BoundIsImm != Bound.IsImm)
    return false;
  if (LiveOut.test(Shared.IndexReg))
    return false;
  if (Scratch.size() < 2 || !llvm::is_contained(Scratch, Shared.IndexReg))
    return false;
  return !hasDefBetween(BC, BB, Shared.SrcPos, SrcPos, Shared.IndexReg);
}

/// Select the registers for the sequence inserted after the source load. A
/// shared index is kept when one is available, otherwise the index is
/// recomputed (and re-clamped); with a single dead register the duplicated load
/// overwrites the index, which is then recomputed for every source load.
ScratchRegs selectScratchRegs(ArrayRef<MCPhysReg> Scratch,
                              std::optional<MCPhysReg> SharedIndexReg) {
  ScratchRegs Regs;
  if (SharedIndexReg) {
    Regs.ReuseIndex = true;
    Regs.IndexReg = *SharedIndexReg;
    Regs.ValReg = Scratch[0] == Regs.IndexReg ? Scratch[1] : Scratch[0];
    return Regs;
  }
  Regs.IndexReg = Scratch[0];
  Regs.ValReg = Scratch.size() > 1 ? Scratch[1] : Regs.IndexReg;
  return Regs;
}

/// Build the sequence inserted after the source load:
///   lea   D*Step(IV), IndexReg
///   cmp   Bound, IndexReg           ; or cmp $Imm, IndexReg
///   cmovae IV, IndexReg             ; clamp to the current index
///   mov   Src_mem(..., IndexReg), ValReg
///   prefetcht0 Gather_mem(..., ValReg)
/// The first three instructions are omitted when the block already computed the
/// same index. Return the number of prefetch instructions appended to \p Seq,
/// or 0 if the sequence cannot be built.
unsigned buildInsertionSequence(BinaryContext &BC, const MCInst &SrcInst,
                                const InductionInfo &II,
                                const InductionBound &Bound,
                                ArrayRef<GatherAccess> Gathers,
                                const ScratchRegs &Regs,
                                InstructionListType &Seq) {
  MCInst NewInst;
  if (!Regs.ReuseIndex) {
    const int64_t Delta =
        static_cast<int64_t>(opts::PrefetchDistance) * II.Step;
    BC.MIB->createAddImmNoFlags(NewInst, Regs.IndexReg, II.Reg, Delta);
    Seq.emplace_back(NewInst);

    // Note: the clamp is conservative for inclusive bounds (IV <= Bound): we
    // stop prefetching already when the candidate index equals the bound. This
    // only loses one prefetch and keeps the sequence simple.
    BC.MIB->createCompare(NewInst, Regs.IndexReg, Bound.Reg, Bound.IsImm,
                          Bound.Imm);
    Seq.emplace_back(NewInst);

    BC.MIB->createCondMoveAboveEqual(NewInst, Regs.IndexReg, II.Reg);
    Seq.emplace_back(NewInst);
  }

  // Duplicate the source load, replacing the induction register with the
  // advanced one.
  MCInst Dup;
  Dup.setOpcode(SrcInst.getOpcode());
  for (unsigned Op = 0, NumOps = MCPlus::getNumPrimeOperands(SrcInst);
       Op < NumOps; ++Op)
    Dup.addOperand(SrcInst.getOperand(Op));
  Dup.getOperand(0).setReg(Regs.ValReg);
  if (!BC.MIB->replaceMemOperandVariableReg(Dup, Regs.IndexReg))
    return 0;
  Seq.emplace_back(Dup);

  unsigned NumPrefetches = 0;
  for (const GatherAccess &Gather : Gathers) {
    MCInst Prefetch;
    if (!BC.MIB->createPrefetchFromLoad(Prefetch, *Gather.Template,
                                        Regs.ValReg))
      continue;
    Seq.emplace_back(Prefetch);
    ++NumPrefetches;
  }
  return NumPrefetches;
}

/// Apply the plans collected for one function. Positions within a basic block
/// stay valid as long as the instructions are inserted from the last source
/// load to the first one.
void applyInsertionPlans(MutableArrayRef<InsertionPlan> Plans) {
  llvm::stable_sort(Plans, [](const InsertionPlan &A, const InsertionPlan &B) {
    if (A.BB != B.BB)
      return A.BB < B.BB;
    return A.SrcPos > B.SrcPos;
  });
  for (InsertionPlan &Plan : Plans) {
    auto InsertAt = std::next(Plan.BB->begin() + Plan.SrcPos);
    for (MCInst &NewInst : reverse(Plan.Seq))
      InsertAt = Plan.BB->insertInstruction(InsertAt, NewInst);
  }
}

/// Collects the insertion plans of all hot loops of one function, honoring the
/// per-function, per-basic-block and per-source-load limits. The function is
/// never modified: see InsertionPlan.
class PrefetchPlanner {
public:
  PrefetchPlanner(BinaryFunction &BF, LivenessAnalysis &LA,
                  SmallVectorImpl<InsertionPlan> &Plans)
      : BF(BF), BC(BF.getBinaryContext()), LA(LA),
        FlagsReg(BC.MIB->getFlagsReg()), Plans(Plans),
        LoopWritten(BC.MRI->getNumRegs(), false) {}

  /// Plan the insertions of \p Loops, hottest loop first.
  void planLoops(ArrayRef<BinaryLoop *> Loops);

  unsigned getNumPrefetches() const { return NumPrefetches; }

private:
  /// Plan the insertions of all blocks of \p Loop.
  void planLoop(BinaryLoop &Loop);

  /// Plan the insertions of one basic block of \p CurrentLoop.
  void planBlock(BinaryBasicBlock &BB);

  /// Plan the insertion after the source load at \p SrcPos of \p BB. Return the
  /// number of prefetches of the resulting plan, or 0 if the load is not
  /// suitable. \p Shared is the index computed for a preceding source load of
  /// the same block, if any.
  unsigned planSourceLoad(BinaryBasicBlock &BB, unsigned SrcPos,
                          std::optional<SharedIndex> &Shared);

  bool limitReached() const {
    return NumPrefetches >= opts::PrefetchMaxPerFunction;
  }

  BinaryFunction &BF;
  BinaryContext &BC;
  LivenessAnalysis &LA;
  const MCPhysReg FlagsReg;
  SmallVectorImpl<InsertionPlan> &Plans;
  /// The loop currently being planned.
  BinaryLoop *CurrentLoop{nullptr};
  /// The registers written by any instruction of \p CurrentLoop.
  BitVector LoopWritten;
  /// The blocks already planned in the context of a hotter loop. Since the
  /// loops are sorted by their back-edge count, inner loops are handled before
  /// the outer loops that also contain their blocks.
  DenseSet<BinaryBasicBlock *> Analyzed;
  /// The number of prefetch instructions planned so far.
  unsigned NumPrefetches{0};
};

void PrefetchPlanner::planLoops(ArrayRef<BinaryLoop *> Loops) {
  for (BinaryLoop *Loop : Loops) {
    if (limitReached())
      break;
    planLoop(*Loop);
  }
}

void PrefetchPlanner::planLoop(BinaryLoop &Loop) {
  CurrentLoop = &Loop;
  computeLoopWrittenRegs(BC, Loop, LoopWritten);
  for (BinaryBasicBlock *BB : Loop.blocks()) {
    if (limitReached())
      break;
    // A basic block is only analyzed once: in the context of the hottest loop
    // that contains it.
    if (BB->isCold() || !Analyzed.insert(BB).second)
      continue;
    planBlock(*BB);
  }
}

void PrefetchPlanner::planBlock(BinaryBasicBlock &BB) {
  // The advanced induction variable currently available in this block.
  std::optional<SharedIndex> Shared;
  unsigned NumSources = 0;
  for (unsigned Idx = 0; Idx < BB.size();) {
    if (limitReached() || NumSources >= opts::PrefetchMaxPerBlock)
      break;
    const unsigned SrcPos = Idx++;
    const unsigned Planned = planSourceLoad(BB, SrcPos, Shared);
    if (!Planned)
      continue;
    NumPrefetches += Planned;
    ++NumSources;
  }
}

unsigned PrefetchPlanner::planSourceLoad(BinaryBasicBlock &BB, unsigned SrcPos,
                                         std::optional<SharedIndex> &Shared) {
  MCInst &SrcInst = BB.getInstructionAtIndex(SrcPos);
  MCPhysReg SrcDst = 0;
  if (!isPlainLoad(BC, SrcInst, SrcDst))
    return 0;

  // The source load has to be indexed by the loop induction variable.
  InductionInfo II;
  SmallVector<std::pair<const MCInst *, BinaryBasicBlock *>, 4> Writers;
  if (!findInductionVariable(BC, *CurrentLoop, SrcInst, LoopWritten, II,
                             Writers)) {
    LLVM_DEBUG(dbgs() << "PREFETCH: no induction variable at " << BB.getOffset()
                      << "\n");
    return 0;
  }

  // The induction variable must not be updated before the insertion point,
  // otherwise the prefetch distance would be off.
  if (!areUpdatesAfterSource(BF, BB, SrcPos, Writers))
    return 0;

  // Find a dominating loop exit test to bound the induction variable.
  InductionBound Bound;
  if (!findLoopBound(BC, *CurrentLoop, II.Reg, LoopWritten, Bound)) {
    LLVM_DEBUG(dbgs() << "PREFETCH: no loop bound at " << BB.getOffset()
                      << "\n");
    return 0;
  }

  SmallVector<GatherAccess, 4> Gathers =
      collectGathers(BC, BF, *CurrentLoop, BB, SrcPos, SrcDst, LoopWritten);
  if (Gathers.empty()) {
    LLVM_DEBUG(dbgs() << "PREFETCH: no gather access for the load at "
                      << BB.getOffset() << "\n");
    return 0;
  }

  // Flags must be free right after the source load.
  const BitVector LiveOut = LA.getLiveOut(SrcInst);
  if (LiveOut.anyCommon(BC.MIB->getAliases(FlagsReg))) {
    LLVM_DEBUG(dbgs() << "PREFETCH: flags are live at " << BB.getOffset()
                      << "\n");
    return 0;
  }

  SmallVector<MCPhysReg, 8> Scratch = getScratchRegs(BC, LiveOut);
  llvm::erase_if(Scratch,
                 [&](MCPhysReg Reg) { return Reg == II.Reg || Reg == SrcDst; });
  if (Scratch.empty()) {
    LLVM_DEBUG(dbgs() << "PREFETCH: no scratch register at " << BB.getOffset()
                      << "\n");
    return 0;
  }

  // The advanced index already computed for this block can be reused.
  std::optional<MCPhysReg> ReusedIndex;
  if (Shared &&
      canReuseSharedIndex(BC, BB, SrcPos, *Shared, II, Bound, LiveOut, Scratch))
    ReusedIndex = Shared->IndexReg;
  if (!ReusedIndex)
    Shared.reset();
  const ScratchRegs Regs = selectScratchRegs(Scratch, ReusedIndex);

  InstructionListType Seq;
  const unsigned PlannedPrefetches =
      buildInsertionSequence(BC, SrcInst, II, Bound, Gathers, Regs, Seq);
  if (!PlannedPrefetches)
    return 0;

  LLVM_DEBUG(dbgs() << "PREFETCH: inserting " << PlannedPrefetches
                    << " prefetch(es) in " << BF.getPrintName()
                    << " for source load at " << BB.getOffset() << " (IV step "
                    << II.Step << ", distance " << opts::PrefetchDistance
                    << ")\n");

  // Remember the advanced index of this block for the following source loads.
  // Only a freshly computed index that is still live after the duplicated load
  // can be shared.
  if (!Regs.ReuseIndex && Regs.ValReg != Regs.IndexReg)
    Shared = SharedIndex{II.Reg,      Bound.Reg,     Bound.Imm, II.Step,
                         Bound.IsImm, Regs.IndexReg, SrcPos};

  // The sequence is inserted after the source load once all plans for this
  // function have been collected.
  Plans.push_back({&BB, SrcPos, std::move(Seq), PlannedPrefetches});
  return PlannedPrefetches;
}

} // anonymous namespace

unsigned PrefetchInsertion::runOnFunction(BinaryFunction &BF, RegAnalysis &RA) {
  if (!isCandidateFunction(BF))
    return 0;

  BF.constructDomTree();
  BF.calculateLoopInfo();

  SmallVector<BinaryLoop *, 8> Loops;
  collectHotLoops(BF, Loops);
  if (Loops.empty()) {
    LLVM_DEBUG(dbgs() << "PREFETCH: skip " << BF.getPrintName()
                      << " (no hot loop)\n");
    return 0;
  }
  LLVM_DEBUG(dbgs() << "PREFETCH: " << BF.getPrintName() << ": " << Loops.size()
                    << " hot loop(s), hottest back-edge count "
                    << Loops.front()->TotalBackEdgeCount << "\n");

  DataflowInfoManager Info(BF, &RA, nullptr);
  SmallVector<InsertionPlan, 16> Plans;
  PrefetchPlanner Planner(BF, Info.getLivenessAnalysis(), Plans);
  Planner.planLoops(Loops);
  applyInsertionPlans(Plans);

  const unsigned NumInserted = Planner.getNumPrefetches();
  if (NumInserted)
    Modified.insert(&BF);
  return NumInserted;
}

Error PrefetchInsertion::runOnFunctions(BinaryContext &BC) {
  if (opts::PrefetchInsertionMode == opts::PF_None)
    return Error::success();

  if (!BC.isX86()) {
    BC.errs() << "BOLT-ERROR: " << getName() << " is supported only on X86\n";
    return Error::success();
  }
  if (!BC.MIB->supportsDataPrefetch()) {
    BC.errs() << "BOLT-WARNING: target does not support data prefetch\n";
    return Error::success();
  }

  auto &BFs = BC.getBinaryFunctions();
  BinaryFunctionCallGraph CG = buildCallGraph(BC);
  RegAnalysis RA(BC, &BFs, &CG);

  uint64_t NumPrefetches = 0;
  uint64_t NumFunctions = 0;
  for (auto &KV : BFs) {
    BinaryFunction &BF = KV.second;
    if (!BF.hasValidProfile() || BF.isIgnored())
      continue;
    const unsigned NumInserted = runOnFunction(BF, RA);
    if (NumInserted) {
      NumPrefetches += NumInserted;
      ++NumFunctions;
    }
  }

  if (opts::Verbosity >= 1 || NumPrefetches)
    BC.outs() << "BOLT-INFO: prefetch insertion: inserted " << NumPrefetches
              << " prefetch(es) in " << NumFunctions << " function(s)\n";
  return Error::success();
}

} // namespace bolt
} // namespace llvm
