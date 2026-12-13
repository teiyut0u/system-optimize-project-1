# REQUIRES: system-linux

## Check that the prefetch insertion pass considers loops nested in a cold
## outer loop. The hot loop below is the inner one; the outer loop is executed
## only twice. Without nested loop support the pass finds no hot loop.

# RUN: llvm-mc -filetype=obj -triple x86_64-unknown-unknown %s -o %t.o
# RUN: link_fdata %s %t.o %t.fdata
# RUN: %clang %cflags -no-pie %t.o -o %t.exe -Wl,-q

# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.out \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 --prefetch-min-count=100 \
# RUN:   -print-prefetch | FileCheck --check-prefix=NESTED %s
# NESTED: BOLT-INFO: prefetch insertion: inserted 1 prefetch(es) in 1 function(s)
# NESTED: leaq
# NESTED-NEXT: cmpq
# NESTED-NEXT: cmovaeq
# NESTED-NEXT: movq
# NESTED-NEXT: prefetcht0

## The same binary without nested loop support: the outer loop is the only
## top-level loop and it is cold, so nothing is inserted.
# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.outer \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 --prefetch-min-count=100 \
# RUN:   --prefetch-nested-loops=false | FileCheck --check-prefix=OUTER %s
# OUTER-NOT: BOLT-INFO: prefetch insertion

## Profile: the inner loop is hot. The back edge of the outer loop has no
## profile, so the outer loop is not considered hot.
# FDATA: 0 [unknown] 0 1 main 0 0 1
# FDATA: 1 main #.Jback# 1 main #.Jloop# 0 10000

	.text
	.globl	main
	.type	main, %function
	.size	main, .Jend-main
main:
	xorl	%eax, %eax
	xorl	%r12d, %r12d
	xorl	%r13d, %r13d
.Jouter:
	xorl	%ecx, %ecx
.Jloop:
	cmpq	%rdx, %rcx
	jae	.Jinnerdone
	movq	(%rsi,%rcx,8), %r8
	movq	(%rdi,%r8,8), %rax
	addq	%rax, %r13
	incq	%rcx
.Jback:
	jmp	.Jloop
.Jinnerdone:
	incq	%r12
.Jouterback:
	cmpq	$2, %r12
	jl	.Jouter
	retq
# For relocations against .text
	call	exit
.Jend:
