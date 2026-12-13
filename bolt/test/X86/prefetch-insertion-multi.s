# REQUIRES: system-linux

## Check that the prefetch insertion pass handles several source loads in the
## same basic block and gathers whose address register is materialized by an
## LEA from the value of the source load. Both behaviors can be disabled.
##
## The two source loads share the same induction variable, step and bound, so
## the advanced index is clamped once and only a second load is issued for the
## second source load (the shared index register is reused).

# RUN: llvm-mc -filetype=obj -triple x86_64-unknown-unknown %s -o %t.o
# RUN: link_fdata %s %t.o %t.fdata
# RUN: %clang %cflags -no-pie %t.o -o %t.exe -Wl,-q

## One prefetch for the LEA-materialized address of the first source load and
## one for the direct gather of the second one.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.out \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 --prefetch-min-count=100 \
# RUN:   -print-prefetch | FileCheck --check-prefix=ALL %s
# ALL: BOLT-INFO: prefetch insertion: inserted 2 prefetch(es) in 1 function(s)
# ALL: leaq
# ALL-NEXT: cmpq
# ALL-NEXT: cmovaeq
# ALL-NEXT: movq
# ALL-NEXT: prefetcht0
# ALL-NEXT: movq
# ALL-NEXT: movq
# ALL-NEXT: prefetcht0

## Without LEA indirection only the direct gather of the second source load is
## prefetched.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.nolea \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 --prefetch-min-count=100 \
# RUN:   --prefetch-indirect-index=false -print-prefetch \
# RUN:   | FileCheck --check-prefix=NOLEA %s
# NOLEA: BOLT-INFO: prefetch insertion: inserted 1 prefetch(es) in 1 function(s)

## Profile: the loop is hot.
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
	movq	8(%rsi,%rcx,8), %r9
	leaq	(%rdi,%r8,8), %r10
	movq	(%r10), %rax
	movq	(%rdi,%r9,8), %r11
	addq	%r11, %rax
	incq	%rcx
.Jback:
	jmp	.Jloop
.Jexit:
	retq
# For relocations against .text
	call	exit
.Jend:
