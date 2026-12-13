# REQUIRES: system-linux

## Check that the prefetch insertion pass inserts a prefetch for a hot gather
## loop (data[index[i]]) and that it does not fire when disabled or when the
## loop is not hot enough.

# RUN: llvm-mc -filetype=obj -triple x86_64-unknown-unknown %s -o %t.o
# RUN: link_fdata %s %t.o %t.fdata
# RUN: %clang %cflags -no-pie %t.o -o %t.exe -Wl,-q

## Disabled: no prefetch insertion.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.none \
# RUN:   --prefetch-insertion=none | FileCheck --check-prefix=OFF %s
# OFF-NOT: BOLT-INFO: prefetch insertion

## Hot gather loop: one prefetch for data[index[i]] is inserted.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.out \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 \
# RUN:   --prefetch-min-count=100 -print-prefetch \
# RUN:   | FileCheck --check-prefix=HOT %s
# HOT: BOLT-INFO: prefetch insertion: inserted 1 prefetch(es) in 1 function(s)

## The inserted sequence clamps the duplicated index with the loop bound,
## reloads the index and prefetches the gather address.
# HOT: leaq
# HOT-NEXT: cmpq
# HOT-NEXT: cmovaeq
# HOT-NEXT: movq
# HOT-NEXT: prefetcht0

## 'profile' mode without a memory profile: gather loads are not known to miss,
## so nothing is inserted.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.noprof \
# RUN:   --prefetch-insertion=profile | FileCheck --check-prefix=PROFILE %s
# PROFILE-NOT: BOLT-INFO: prefetch insertion

## The same loop, but with the hotness threshold above the profile count.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.cold \
# RUN:   --prefetch-insertion=hot --prefetch-min-count=100000 \
# RUN:   | FileCheck --check-prefix=NOTHOT %s
# NOTHOT-NOT: BOLT-INFO: prefetch insertion

## Profile: the back edge of the gather loop is taken 10000 times.
# FDATA: 0 [unknown] 0 1 main 0 0 1
# FDATA: 1 main #.Jback# 1 main #.Jloop# 0 10000

	.text
	.globl	main
	.type	main, %function
	.size	main, .Jend-main
main:
	xorl	%eax, %eax
	xorl	%ecx, %ecx
.Jloop:
	cmpq	%rdx, %rcx
	jae	.Jexit
	movq	(%rsi,%rcx,8), %r8
	movq	(%rdi,%r8,8), %r9
	addq	%r9, %rax
	incq	%rcx
.Jback:
	jmp	.Jloop
.Jexit:
	retq
# For relocations against .text
	call	exit
.Jend:
