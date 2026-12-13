# REQUIRES: system-linux

## Check that a gather whose address register is the 32-bit sub-register of the
## register that received the loaded value is recognized. A 32-bit load
## zero-extends, so the 64-bit register used in the address holds exactly the
## loaded value (this is what compilers emit for `uint32_t v = index[i];`).

# RUN: llvm-mc -filetype=obj -triple x86_64-unknown-unknown %s -o %t.o
# RUN: link_fdata %s %t.o %t.fdata
# RUN: %clang %cflags -no-pie %t.o -o %t.exe -Wl,-q

# RUN: llvm-bolt %t.exe --data %t.fdata -o %t.out \
# RUN:   --prefetch-insertion=hot --prefetch-distance=8 --prefetch-min-count=100 \
# RUN:   -print-prefetch | FileCheck --check-prefix=ALL %s
# ALL: BOLT-INFO: prefetch insertion: inserted 1 prefetch(es) in 1 function(s)
# ALL: leaq
# ALL-NEXT: cmpq
# ALL-NEXT: cmovaeq
# ALL-NEXT: movl
# ALL-NEXT: prefetcht0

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
	## Source load into a 32-bit register.
	movl	(%rsi,%rcx,4), %r8d
	## The address uses the corresponding 64-bit register.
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
