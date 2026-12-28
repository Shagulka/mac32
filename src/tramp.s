# Mode switches between 64-bit host code and 32-bit guest code.
# Everything from _t_start to _t_end is copied into a page below 4 GB, so
# addresses the 32-bit side uses fit in 32 bits. Position-independent only.
#
# Rosetta facts (see docs/journal.md): enter 32-bit mode with a far return (or
# iretq, which is slower) to an LDT code selector; leave with a far return to
# 0x2b. ljmp from 64-bit mode does not switch modes.

	.text
	.globl _t_start, _t_end, _t_call32, _t_hostcall32
	.globl _t_cs32, _t_ds32, _t_tsd_off, _t_dispatch
	.p2align 4
_t_start:

# uint64_t t_call32(g32 eip, g32 esp, double *st0_out)
#   esp: 16-byte aligned start of the cdecl argument block, already filled.
#   Returns edx:eax. If st0_out, pops st(0) into it.
#   The host rsp is kept in a pthread TSD slot (%gs:off) so calls can nest.
_t_call32:
	push %rbp
	mov  %rsp, %rbp
	push %rbx
	push %r12
	push %r13
	push %r14
	push %r15
	push %rdx			# st0_out
	mov  _t_tsd_off(%rip), %rax
	pushq %gs:(%rax)		# outer call's saved rsp
	mov  %rsp, %gs:(%rax)

	sub  $4, %esi
	lea  back32(%rip), %rax
	movl %eax, (%rsi)		# 32-bit return address

	movzwl _t_ds32(%rip), %eax	# loading a segment register costs 15 ns
	mov  %ds, %ecx
	cmp  %ecx, %eax
	jne  1f
	mov  %es, %ecx
	cmp  %ecx, %eax
	je   2f
1:	mov  %ax, %ds
	mov  %ax, %es
2:	movzwl _t_cs32(%rip), %eax
	mov  %rsi, %rsp			# the frame goes just below esp
	pushq %rax			# cs
	pushq %rdi			# eip
	lretq
	int3

	.code64
back64:
	mov  _t_tsd_off(%rip), %rcx
	mov  %gs:(%rcx), %rsp
	popq %gs:(%rcx)
	pop  %rcx			# st0_out
	test %rcx, %rcx
	jz   2f
	fstpl (%rcx)
2:	shl  $32, %rdx
	mov  %eax, %eax
	or   %rdx, %rax
	pop  %r15
	pop  %r14
	pop  %r13
	pop  %r12
	pop  %rbx
	pop  %rbp
	ret

	.code64
hostcall64:
	mov  %esp, %esp			# clear the upper half
	mov  %rsp, %rbx
	and  $-16, %rsp
	sub  $32, %rsp			# struct hres
	movq $0, (%rsp)
	movq $0, 8(%rsp)
	movq $0, 16(%rsp)
	mov  16(%rbx), %edi		# idx
	lea  24(%rbx), %rsi		# args
	mov  %rsp, %rdx
	call *_t_dispatch(%rip)
	mov  16(%rsp), %ecx		# flags
	test $1, %ecx
	jz   3f
	fldl 8(%rsp)			# x87 stack is shared by both modes
3:	mov  (%rsp), %rax
	mov  %rax, %rdx
	shr  $32, %rdx
	lea  hostret32(%rip), %r8
	lea  hostret32_pop4(%rip), %r9
	test $2, %ecx
	cmovnz %r9, %r8
	movzwl _t_cs32(%rip), %ecx
	mov  %rbx, %rsp
	pushq %rcx			# cs
	pushq %r8			# eip
	lretq
	int3

# ---- 32-bit code, on its own page --------------------------------------------
# Kept apart from the 64-bit code, with a trap after every mode switch, as a
# precaution against a translator decoding one mode's bytes in the other.
	.p2align 12
	.code32
back32:
	call 1f
1:	pop  %ecx
	lea  (back64 - 1b)(%ecx), %ecx
	pushl $0x2b
	pushl %ecx
	lret
	int3

# Guest -> host. Import stubs are "push $idx; jmp _t_hostcall32".
# Guest stack on entry: [idx][ret][args...]
	.code32
_t_hostcall32:
	push %ebp
	push %esi
	push %edi
	push %ebx			# [ebx][edi][esi][ebp][idx][ret][args]
	call 1f
1:	pop  %ecx
	lea  (hostcall64 - 1b)(%ecx), %ecx
	pushl $0x2b
	pushl %ecx
	lret
	int3

	.code32
hostret32:
	pop  %ebx
	pop  %edi
	pop  %esi
	pop  %ebp
	add  $4, %esp			# idx
	ret
hostret32_pop4:
	pop  %ebx
	pop  %edi
	pop  %esi
	pop  %ebp
	add  $4, %esp
	ret  $4

# ---- Hybrid fast paths: common libc calls answered in 32-bit code -----------
# A host call costs ~120 ns under Rosetta before it does any work, so small and
# simple calls are finished here without leaving 32-bit mode. What is large or
# unusual goes to the ordinary host stub: SLOW is a jmp that cpu_fast_bind points
# at it, taken with the stack exactly as the guest's call left it.
#
# i386 cdecl: eax, ecx, edx and all xmm registers are free to use, and so are the
# argument slots. No x87 arithmetic: only the flds/fldl that the ABI wants for a
# floating-point result.
	.macro SLOW name
	.globl \name
\name:	.byte 0xe9			# jmp rel32
	.long 0
	int3
	.endm
	.macro FAST name
	.globl \name
	.p2align 4
\name:
	.endm

# Largest sizes done here, from measurements on an M1 Pro: up to these the 32-bit
# loop is no slower than the host at any alignment; above, a misaligned
# destination loses up to 12%. The other functions win at every size (memcmp:
# 1.8 times at 32 MB) and have no limit.
	.set COPY_MAX, 64 << 10
	.set SET_MAX, 128 << 10

# void *memmove(void *d, const void *s, size_t n), and memcpy: the system's memcpy
# is memmove, and old programs depend on it. Every block is loaded in full before
# any of it is stored, so overlap is safe.
FAST _g32_memmove
	movl 12(%esp), %ecx
	movl 4(%esp), %eax
	movl 8(%esp), %edx
	cmpl $16, %ecx
	jb   3f
	cmpl $32, %ecx
	ja   1f
	movups (%edx), %xmm0
	movups -16(%edx,%ecx), %xmm1
	movups %xmm0, (%eax)
	movups %xmm1, -16(%eax,%ecx)
	ret
1:	cmpl $64, %ecx
	ja   5f
	movups (%edx), %xmm0
	movups 16(%edx), %xmm1
	movups -32(%edx,%ecx), %xmm2
	movups -16(%edx,%ecx), %xmm3
	movups %xmm0, (%eax)
	movups %xmm1, 16(%eax)
	movups %xmm2, -32(%eax,%ecx)
	movups %xmm3, -16(%eax,%ecx)
	ret
3:	cmpl $8, %ecx
	jb   4f
	movq (%edx), %xmm0
	movq -8(%edx,%ecx), %xmm1
	movq %xmm0, (%eax)
	movq %xmm1, -8(%eax,%ecx)
	ret
4:	cmpl $4, %ecx
	jb   2f
	movd (%edx), %xmm0
	movd -4(%edx,%ecx), %xmm1
	movd %xmm0, (%eax)
	movd %xmm1, -4(%eax,%ecx)
	ret
2:	testl %ecx, %ecx
	jz   2f
	pushl %ebx
	movzbl (%edx), %ebx		# n = 1..3: first, middle and last byte
	movb -1(%edx,%ecx), %bh
	shrl $1, %ecx
	movb (%edx,%ecx), %dl
	movb %dl, (%eax,%ecx)
	movl 16(%esp), %ecx
	movb %bl, (%eax)
	movb %bh, -1(%eax,%ecx)
	popl %ebx
2:	ret
5:	cmpl $COPY_MAX, %ecx
	ja   _g32_memmove_slow
	subl %edx, %eax			# d inside [s, s+n): copy from the end
	cmpl %ecx, %eax
	leal (%eax,%edx), %eax
	jb   7f
	movups -64(%edx,%ecx), %xmm4	# the last 64 bytes, stored last
	movups -48(%edx,%ecx), %xmm5
	movups -32(%edx,%ecx), %xmm6
	movups -16(%edx,%ecx), %xmm7
6:	movups (%edx), %xmm0
	movups 16(%edx), %xmm1
	movups 32(%edx), %xmm2
	movups 48(%edx), %xmm3
	movups %xmm0, (%eax)
	movups %xmm1, 16(%eax)
	movups %xmm2, 32(%eax)
	movups %xmm3, 48(%eax)
	addl $64, %edx
	addl $64, %eax
	subl $64, %ecx
	cmpl $64, %ecx
	ja   6b
	movups %xmm4, -64(%eax,%ecx)
	movups %xmm5, -48(%eax,%ecx)
	movups %xmm6, -32(%eax,%ecx)
	movups %xmm7, -16(%eax,%ecx)
	movl 4(%esp), %eax
	ret
7:	movups (%edx), %xmm4		# the first 64 bytes, stored last
	movups 16(%edx), %xmm5
	movups 32(%edx), %xmm6
	movups 48(%edx), %xmm7
8:	movups -16(%edx,%ecx), %xmm0
	movups -32(%edx,%ecx), %xmm1
	movups -48(%edx,%ecx), %xmm2
	movups -64(%edx,%ecx), %xmm3
	movups %xmm0, -16(%eax,%ecx)
	movups %xmm1, -32(%eax,%ecx)
	movups %xmm2, -48(%eax,%ecx)
	movups %xmm3, -64(%eax,%ecx)
	subl $64, %ecx
	cmpl $64, %ecx
	ja   8b
	movups %xmm4, (%eax)
	movups %xmm5, 16(%eax)
	movups %xmm6, 32(%eax)
	movups %xmm7, 48(%eax)
	ret
SLOW _g32_memmove_slow

# void bzero(void *d, size_t n)
FAST _g32_bzero
	movl 8(%esp), %ecx
	movl 4(%esp), %eax
	cmpl $SET_MAX, %ecx
	ja   _g32_bzero_slow
	xorl %edx, %edx
	pxor %xmm0, %xmm0
	jmp  set
SLOW _g32_bzero_slow

# void *memset(void *d, int c, size_t n)
FAST _g32_memset
	movl 12(%esp), %ecx
	movzbl 8(%esp), %edx
	movl 4(%esp), %eax
	cmpl $SET_MAX, %ecx
	ja   _g32_memset_slow
	imull $0x01010101, %edx, %edx
	movd %edx, %xmm0
	pshufd $0, %xmm0, %xmm0
set:	cmpl $16, %ecx			# eax d, ecx n, edx and xmm0 the pattern
	jb   3f
	movups %xmm0, (%eax)
	movups %xmm0, -16(%eax,%ecx)
	cmpl $32, %ecx
	jbe  2f
	movups %xmm0, 16(%eax)
	movups %xmm0, -32(%eax,%ecx)
	cmpl $64, %ecx
	jbe  2f
	movups %xmm0, -48(%eax,%ecx)
	movups %xmm0, -64(%eax,%ecx)
1:	movups %xmm0, (%eax)
	movups %xmm0, 16(%eax)
	movups %xmm0, 32(%eax)
	movups %xmm0, 48(%eax)
	addl $64, %eax
	subl $64, %ecx
	cmpl $64, %ecx
	ja   1b
	movl 4(%esp), %eax
2:	ret
3:	cmpl $4, %ecx
	jb   4f
	movl %edx, (%eax)
	movl %edx, -4(%eax,%ecx)
	cmpl $8, %ecx
	jbe  2b
	movl %edx, 4(%eax)
	movl %edx, -8(%eax,%ecx)
	ret
4:	testl %ecx, %ecx
	jz   2b
	movb %dl, (%eax)
	movb %dl, -1(%eax,%ecx)
	shrl $1, %ecx
	movb %dl, (%eax,%ecx)
	ret
SLOW _g32_memset_slow

# int memcmp(const void *a, const void *b, size_t n): the difference of the first
# two bytes that differ, as the system's does
FAST _g32_memcmp
	pushl %ebx
	movl 16(%esp), %ecx
	movl 8(%esp), %eax
	movl 12(%esp), %edx
	cmpl $16, %ecx
	jb   5f
	cmpl $64, %ecx
	jb   3f
2:	movups (%eax), %xmm0
	movups (%edx), %xmm1
	pcmpeqb %xmm1, %xmm0
	movups 16(%eax), %xmm2
	movups 16(%edx), %xmm3
	pcmpeqb %xmm3, %xmm2
	movups 32(%eax), %xmm4
	movups 32(%edx), %xmm5
	pcmpeqb %xmm5, %xmm4
	movups 48(%eax), %xmm6
	movups 48(%edx), %xmm7
	pcmpeqb %xmm7, %xmm6
	pand %xmm0, %xmm2
	pand %xmm4, %xmm6
	pand %xmm2, %xmm6
	pmovmskb %xmm6, %ebx
	cmpl $0xffff, %ebx
	jne  3f				# somewhere in these 64: find it below
	addl $64, %eax
	addl $64, %edx
	subl $64, %ecx
	cmpl $64, %ecx
	jae  2b
3:	cmpl $16, %ecx
	jb   4f
	movups (%eax), %xmm0
	movups (%edx), %xmm1
	pcmpeqb %xmm1, %xmm0
	pmovmskb %xmm0, %ebx
	xorl $0xffff, %ebx
	jnz  8f
	addl $16, %eax
	addl $16, %edx
	subl $16, %ecx
	jmp  3b
4:	testl %ecx, %ecx		# 0..15 left, and at least 16 behind: step back
	jz   7f
	movups -16(%eax,%ecx), %xmm0
	movups -16(%edx,%ecx), %xmm1
	leal -16(%eax,%ecx), %eax
	leal -16(%edx,%ecx), %edx
	pcmpeqb %xmm1, %xmm0
	pmovmskb %xmm0, %ebx
	xorl $0xffff, %ebx
	jnz  8f
7:	xorl %eax, %eax
	popl %ebx
	ret
5:	cmpl $4, %ecx
	jb   6f
	movl (%eax), %ebx
	xorl (%edx), %ebx
	jnz  0f
	addl $4, %eax
	addl $4, %edx
	subl $4, %ecx
	jmp  5b
0:	bsfl %ebx, %ebx
	shrl $3, %ebx
	jmp  0f
6:	testl %ecx, %ecx
	jz   7b
	movzbl (%eax), %ebx
	cmpb (%edx), %bl
	jne  1f
	incl %eax
	incl %edx
	decl %ecx
	jmp  6b
1:	xorl %ebx, %ebx
	jmp  0f
8:	bsfl %ebx, %ebx
0:	movzbl (%eax,%ebx), %eax
	movzbl (%edx,%ebx), %edx
	subl %edx, %eax
	popl %ebx
	ret

# size_t strlen(const char *s). Aligned loads never touch a page the string is
# not on.
	.macro STRLEN reg, s		# reg: s in, length out; s: where s is kept; uses ecx, edx, xmm0-2
	movl \reg, %ecx
	andl $15, %ecx
	andl $-16, \reg
	pxor %xmm0, %xmm0
	pcmpeqb (\reg), %xmm0
	pmovmskb %xmm0, %edx
	shrl %cl, %edx
	testl %edx, %edx
	jnz  8f
	pxor %xmm0, %xmm0
1:	addl $16, \reg
	testl $63, \reg
	jz   2f
	movdqa (\reg), %xmm1
	pcmpeqb %xmm0, %xmm1
	pmovmskb %xmm1, %edx
	testl %edx, %edx
	jz   1b
	jmp  7f
2:	movdqa (\reg), %xmm1		# 64 bytes at a time
	pminub 16(\reg), %xmm1
	movdqa 32(\reg), %xmm2
	pminub 48(\reg), %xmm2
	pminub %xmm2, %xmm1
	pcmpeqb %xmm0, %xmm1
	pmovmskb %xmm1, %edx
	addl $64, \reg
	testl %edx, %edx
	jz   2b
	subl $80, \reg
3:	addl $16, \reg
	movdqa (\reg), %xmm1
	pcmpeqb %xmm0, %xmm1
	pmovmskb %xmm1, %edx
	testl %edx, %edx
	jz   3b
7:	bsfl %edx, %edx
	addl %edx, \reg
	subl \s, \reg
	jmp  9f
8:	bsfl %edx, \reg
9:
	.endm
FAST _g32_strlen
	movl 4(%esp), %eax
	STRLEN %eax, 4(%esp)
	ret

# char *strcpy(char *d, const char *s)
FAST _g32_strcpy
	movl 8(%esp), %eax
	STRLEN %eax, 8(%esp)
	leal 1(%eax), %ecx
	movl 4(%esp), %eax
	movl 8(%esp), %edx
	pushl %ecx
	pushl %edx
	pushl %eax
	call _g32_memmove
	addl $12, %esp
	ret

# char *strchr(const char *s, int c)
FAST _g32_strchr
	movl 4(%esp), %eax
	movzbl 8(%esp), %edx
	imull $0x01010101, %edx, %edx
	movd %edx, %xmm1
	pshufd $0, %xmm1, %xmm1
	pxor %xmm0, %xmm0
	movl %eax, %ecx
	andl $15, %ecx
	andl $-16, %eax
	movdqa (%eax), %xmm2
	movdqa %xmm2, %xmm3
	pcmpeqb %xmm1, %xmm2
	pcmpeqb %xmm0, %xmm3
	por  %xmm3, %xmm2
	pmovmskb %xmm2, %edx
	shrl %cl, %edx
	shll %cl, %edx
	testl %edx, %edx
	jnz  2f
1:	addl $16, %eax
	testl $63, %eax
	jz   4f
5:	movdqa (%eax), %xmm2
	movdqa %xmm2, %xmm3
	pcmpeqb %xmm1, %xmm2
	pcmpeqb %xmm0, %xmm3
	por  %xmm3, %xmm2
	pmovmskb %xmm2, %edx
	testl %edx, %edx
	jz   1b
	jmp  2f
4:	movdqa (%eax), %xmm2		# 64 at a time: min(x, x^c) is 0 at c and at the end
	movdqa 16(%eax), %xmm3
	movdqa 32(%eax), %xmm4
	movdqa 48(%eax), %xmm5
	movdqa %xmm2, %xmm6
	movdqa %xmm3, %xmm7
	pxor %xmm1, %xmm6
	pxor %xmm1, %xmm7
	pminub %xmm6, %xmm2
	pminub %xmm7, %xmm3
	movdqa %xmm4, %xmm6
	movdqa %xmm5, %xmm7
	pxor %xmm1, %xmm6
	pxor %xmm1, %xmm7
	pminub %xmm6, %xmm4
	pminub %xmm7, %xmm5
	pminub %xmm3, %xmm2
	pminub %xmm5, %xmm4
	pminub %xmm4, %xmm2
	pcmpeqb %xmm0, %xmm2
	pmovmskb %xmm2, %edx
	testl %edx, %edx
	jnz  5b				# in this block: the 16-byte steps find it
	addl $64, %eax
	jmp  4b
2:	bsfl %edx, %edx
	movb (%eax,%edx), %cl		# c or the end, whichever came first
	addl %edx, %eax
	cmpb 8(%esp), %cl
	jne  3f
	ret
3:	xorl %eax, %eax
	ret

# int strcmp(const char *a, const char *b)
FAST _g32_strcmp
	movl 4(%esp), %ecx
	movl 8(%esp), %edx
	movzbl (%ecx), %eax		# most calls end at the first byte
	cmpb (%edx), %al
	jne  2f
	testb %al, %al
	jz   9f
	pushl %ebx
	pxor %xmm2, %xmm2
4:	movl %ecx, %eax			# how many 16-byte loads both pages allow
	movl %edx, %ebx
	andl $0xfff, %eax
	andl $0xfff, %ebx
	cmpl %ebx, %eax
	jae  5f
	movl %ebx, %eax
5:	negl %eax
	addl $4096, %eax
	shrl $4, %eax
	jz   7f
6:	movdqu (%ecx), %xmm0
	movdqu (%edx), %xmm1
	pcmpeqb %xmm0, %xmm1
	pminub %xmm0, %xmm1		# 0 where they differ or a ends
	pcmpeqb %xmm2, %xmm1
	pmovmskb %xmm1, %ebx
	testl %ebx, %ebx
	jnz  8f
	addl $16, %ecx
	addl $16, %edx
	decl %eax
	jz   4b
	testl $3, %eax
	jnz  6b
3:	movdqu (%ecx), %xmm0		# 64 at a time
	movdqu (%edx), %xmm1
	pcmpeqb %xmm0, %xmm1
	pminub %xmm0, %xmm1
	movdqu 16(%ecx), %xmm3
	movdqu 16(%edx), %xmm4
	pcmpeqb %xmm3, %xmm4
	pminub %xmm3, %xmm4
	movdqu 32(%ecx), %xmm5
	movdqu 32(%edx), %xmm6
	pcmpeqb %xmm5, %xmm6
	pminub %xmm5, %xmm6
	movdqu 48(%ecx), %xmm3
	movdqu 48(%edx), %xmm7
	pcmpeqb %xmm3, %xmm7
	pminub %xmm3, %xmm7
	pminub %xmm4, %xmm1
	pminub %xmm6, %xmm7
	pminub %xmm7, %xmm1
	pcmpeqb %xmm2, %xmm1
	pmovmskb %xmm1, %ebx
	testl %ebx, %ebx
	jnz  6b				# in this block: the 16-byte steps find it
	addl $64, %ecx
	addl $64, %edx
	subl $4, %eax
	jnz  3b
	jmp  4b
7:	movl $16, %ebx			# the page ends within 16 bytes
0:	movzbl (%ecx), %eax
	cmpb (%edx), %al
	jne  1f
	testb %al, %al
	jz   1f
	incl %ecx
	incl %edx
	decl %ebx
	jnz  0b
	jmp  4b
8:	bsfl %ebx, %ebx
	movzbl (%ecx,%ebx), %eax
	addl %ebx, %edx
1:	popl %ebx
2:	movzbl (%edx), %edx
	subl %edx, %eax
9:	ret

# int strncmp(const char *a, const char *b, size_t n)
FAST _g32_strncmp
	pushl %ebx
	movl 8(%esp), %ecx
	movl 12(%esp), %edx
	cmpl $0, 16(%esp)
	je   3f
	movzbl (%ecx), %eax
	cmpb (%edx), %al
	jne  2f
	testb %al, %al
	jz   3f
	pushl %esi
	movl 20(%esp), %esi		# bytes left to compare
	pxor %xmm2, %xmm2
4:	movl %ecx, %eax
	movl %edx, %ebx
	andl $0xfff, %eax
	andl $0xfff, %ebx
	cmpl %ebx, %eax
	jae  5f
	movl %ebx, %eax
5:	negl %eax
	addl $4096, %eax
	shrl $4, %eax
	jz   7f
6:	movdqu (%ecx), %xmm0
	movdqu (%edx), %xmm1
	pcmpeqb %xmm0, %xmm1
	pminub %xmm0, %xmm1
	pcmpeqb %xmm2, %xmm1
	pmovmskb %xmm1, %ebx
	testl %ebx, %ebx
	jnz  8f
	subl $16, %esi
	jbe  9f
	addl $16, %ecx
	addl $16, %edx
	decl %eax
	jz   4b
	testl $3, %eax
	jnz  6b
0:	cmpl $64, %esi
	jbe  6b
	movdqu (%ecx), %xmm0		# 64 at a time
	movdqu (%edx), %xmm1
	pcmpeqb %xmm0, %xmm1
	pminub %xmm0, %xmm1
	movdqu 16(%ecx), %xmm3
	movdqu 16(%edx), %xmm4
	pcmpeqb %xmm3, %xmm4
	pminub %xmm3, %xmm4
	movdqu 32(%ecx), %xmm5
	movdqu 32(%edx), %xmm6
	pcmpeqb %xmm5, %xmm6
	pminub %xmm5, %xmm6
	movdqu 48(%ecx), %xmm3
	movdqu 48(%edx), %xmm7
	pcmpeqb %xmm3, %xmm7
	pminub %xmm3, %xmm7
	pminub %xmm4, %xmm1
	pminub %xmm6, %xmm7
	pminub %xmm7, %xmm1
	pcmpeqb %xmm2, %xmm1
	pmovmskb %xmm1, %ebx
	testl %ebx, %ebx
	jnz  6b				# in this block: the 16-byte steps find it
	subl $64, %esi
	addl $64, %ecx
	addl $64, %edx
	subl $4, %eax
	jnz  0b
	jmp  4b
7:	movl $16, %ebx
0:	movzbl (%ecx), %eax
	cmpb (%edx), %al
	jne  1f
	testb %al, %al
	jz   9f
	decl %esi
	jz   9f
	incl %ecx
	incl %edx
	decl %ebx
	jnz  0b
	jmp  4b
8:	bsfl %ebx, %ebx
	cmpl %esi, %ebx
	jae  9f				# past n
	movzbl (%ecx,%ebx), %eax
	addl %ebx, %edx
1:	popl %esi
2:	movzbl (%edx), %edx
	subl %edx, %eax
	popl %ebx
	ret
9:	popl %esi
3:	xorl %eax, %eax
	popl %ebx
	ret

# int tolower(int), int toupper(int). Above ASCII it depends on the locale.
FAST _g32_tolower
	movl 4(%esp), %eax
	cmpl $128, %eax
	jae  _g32_tolower_slow
	leal -65(%eax), %ecx
	cmpl $26, %ecx
	jae  1f
	addl $32, %eax
1:	ret
SLOW _g32_tolower_slow

FAST _g32_toupper
	movl 4(%esp), %eax
	cmpl $128, %eax
	jae  _g32_toupper_slow
	leal -97(%eax), %ecx
	cmpl $26, %ecx
	jae  1f
	subl $32, %eax
1:	ret
SLOW _g32_toupper_slow

FAST _g32_fpclassifyf
	movl 4(%esp), %ecx
	andl $0x7fffffff, %ecx
	jz   1f
	cmpl $0x00800000, %ecx
	jb   2f
	cmpl $0x7f800000, %ecx
	jb   3f
	je   4f
	movl $1, %eax
	ret
1:	movl $3, %eax
	ret
2:	movl $5, %eax
	ret
3:	movl $4, %eax
	ret
4:	movl $2, %eax
	ret

# float and double math: computed in SSE, returned in st(0)
FAST _g32_sqrtf
	sqrtss 4(%esp), %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
FAST _g32_floorf
	roundss $9, 4(%esp), %xmm0	# 9: down, no inexact
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
FAST _g32_ceilf
	roundss $10, 4(%esp), %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
FAST _g32_fabsf
	andl $0x7fffffff, 4(%esp)
	flds 4(%esp)
	ret
FAST _g32_sqrt
	sqrtsd 4(%esp), %xmm0
	movsd %xmm0, 4(%esp)
	fldl 4(%esp)
	ret
FAST _g32_floor
	roundsd $9, 4(%esp), %xmm0
	movsd %xmm0, 4(%esp)
	fldl 4(%esp)
	ret
FAST _g32_ceil
	roundsd $10, 4(%esp), %xmm0
	movsd %xmm0, 4(%esp)
	fldl 4(%esp)
	ret
FAST _g32_fabs
	andl $0x7fffffff, 8(%esp)
	fldl 4(%esp)
	ret

# ---- OpenGL command ring -------------------------------------------------------
# The commonest void OpenGL calls are written to a buffer here and run in one go
# by gl_ring.c at the thread's next host call. What cannot wait takes the SLOW
# jump to the ordinary host stub, which runs the waiting commands first, so the
# order never changes. gl_ring.c explains when the ring may be used.
#
# A command: [opcode | size in dwords << 16][the call's arguments][array data].
# struct glr in gl_ring.c is the control block. Its address is not known here: an
# instruction that uses it goes through R, which lists the address field (always
# the last four bytes) for glr_init to add the base to.
	.set GLR_WR, 0			# where the next command goes
	.set GLR_END, 4			# the last place a command of any size fits
	.set GLR_WIN, 8			# lowest esp of the 8 MB in which the owner runs
	.set GLR_CLIENT, 12		# not 0: vertex arrays may be in client memory
	.set GLR_ABUF, 16		# bound buffers: a name, 0 unknown, -1 none
	.set GLR_EBUF, 20
	.set GLR_VAO, 24		# bound vertex array object, or -1 unknown
	.set GLR_VAO_EBUF, 64		# GLR_EBUF of each vertex array object
	.set GLR_NVAO, 4096
	.set GLR_WINDOW, 8 << 20
	.set GLR_MAX_COUNT, 64		# largest array count; glr.end leaves room for it

	.pushsection __DATA,__glr_rel
	.globl _glr_rel, _glr_rel_end
	.p2align 2
_glr_rel:
	.popsection
	.pushsection __DATA,__glr_cmd
	.globl _glr_cmd, _glr_cmd_end
	.p2align 3
_glr_cmd:
	.popsection

	.macro R insn:vararg
	\insn
77:	.pushsection __DATA,__glr_rel
	.long 77b - 4 - _t_start
	.popsection
	.endm

# the table gl_ring.c reads: {name, stub, slow jump, opcode}
	.set glr_op, 0
	.macro GLNAME name, stub
	.pushsection __DATA,__glr_cmd
	.quad 78f
	.long _g32_\stub - _t_start, _g32_\stub\()_slow - _t_start, glr_op, 0
	.popsection
	.pushsection __TEXT,__cstring,cstring_literals
78:	.asciz "_\name"
	.popsection
	.endm

# Entry of a stub: ecx = where the command goes, or the slow way out. Each thread's
# esp tells it from the others (32-bit code has no thread register under Rosetta).
	.macro GLSTUB name
	FAST _g32_\name
	movl %esp, %eax
	R subl GLR_WIN, %eax
	R movl GLR_WR, %ecx
	cmpl $GLR_WINDOW, %eax
	jae  _g32_\name\()_slow
	R cmpl GLR_END, %ecx
	ja   _g32_\name\()_slow
	.endm
	.macro GLSTUB_END name, alias
	SLOW _g32_\name\()_slow
	GLNAME \name, \name
	.ifnb \alias
	GLNAME \alias, \name
	.endif
	.set glr_op, glr_op + 1
	.endm

# store the header and n argument dwords, and move the write pointer past them
	.macro GLPUT n
	.if \n == 1
	movl 4(%esp), %eax
	movl %eax, 4(%ecx)
	.elseif \n < 4
	movq 4(%esp), %xmm0
	movq %xmm0, 4(%ecx)
	.if \n == 3
	movl 12(%esp), %eax
	movl %eax, 12(%ecx)
	.endif
	.else
	movups 4(%esp), %xmm0
	movups %xmm0, 4(%ecx)
	.if \n == 5
	movl 20(%esp), %eax
	movl %eax, 20(%ecx)
	.elseif \n == 6
	movq 20(%esp), %xmm0
	movq %xmm0, 20(%ecx)
	.endif
	.endif
	movl $(glr_op | (\n + 1) << 16), (%ecx)
	addl $(4 * \n + 4), %ecx
	R movl %ecx, GLR_WR
	.endm

	.macro GLCMD name, n, alias
	GLSTUB \name
	GLPUT \n
	ret
	GLSTUB_END \name, \alias
	.endm

# glUniform<dw>{f,i}v(location, count, data)
	.macro GLUNIFORM name, dw, alias
	GLSTUB \name
	movl 8(%esp), %eax
	decl %eax
	cmpl $GLR_MAX_COUNT, %eax	# also 0 and negative: the driver's business
	jae  _g32_\name\()_slow
	incl %eax
	imull $\dw, %eax, %eax		# dwords of data
	leal 4(%eax), %edx
	shll $16, %edx
	addl $glr_op, %edx
	movl %edx, (%ecx)
	movq 4(%esp), %xmm0
	movq %xmm0, 4(%ecx)
	movl 12(%esp), %edx
	addl $16, %ecx
	movl %ecx, -4(%ecx)		# data is here now
	jmp  glr_copy
	GLSTUB_END \name, \alias
	.endm

# glUniformMatrix<n>fv(location, count, transpose, data)
	.macro GLMATRIX name, dw, alias
	GLSTUB \name
	movl 8(%esp), %eax
	decl %eax
	cmpl $GLR_MAX_COUNT, %eax
	jae  _g32_\name\()_slow
	incl %eax
	imull $\dw, %eax, %eax
	leal 5(%eax), %edx
	shll $16, %edx
	addl $glr_op, %edx
	movl %edx, (%ecx)
	movups 4(%esp), %xmm0
	movups %xmm0, 4(%ecx)
	movl 16(%esp), %edx
	addl $20, %ecx
	movl %ecx, -4(%ecx)
	jmp  glr_copy
	GLSTUB_END \name, \alias
	.endm

# copy eax dwords from edx to ecx, and end the command there
	.p2align 4
glr_copy:
	subl $4, %eax
	jb   2f
1:	movups (%edx), %xmm0
	movups %xmm0, (%ecx)
	addl $16, %edx
	addl $16, %ecx
	subl $4, %eax
	jae  1b
2:	addl $4, %eax
	jz   4f
3:	movss (%edx), %xmm0
	movss %xmm0, (%ecx)
	addl $4, %edx
	addl $4, %ecx
	decl %eax
	jnz  3b
4:	R movl %ecx, GLR_WR
	ret

	GLUNIFORM glUniform4fv, 4, glUniform4fvARB
	GLUNIFORM glUniform3fv, 3, glUniform3fvARB
	GLUNIFORM glUniform2fv, 2, glUniform2fvARB
	GLUNIFORM glUniform1fv, 1, glUniform1fvARB
	GLUNIFORM glUniform1iv, 1, glUniform1ivARB
	GLMATRIX glUniformMatrix4fv, 16, glUniformMatrix4fvARB
	GLMATRIX glUniformMatrix3fv, 9, glUniformMatrix3fvARB
	GLCMD glUniform1f, 2, glUniform1fARB
	GLCMD glUniform1i, 2, glUniform1iARB
	GLCMD glUseProgram, 1, glUseProgramObjectARB
	GLCMD glBindTexture, 2
	GLCMD glActiveTexture, 1, glActiveTextureARB
	GLCMD glTexParameteri, 3
	GLCMD glEnable, 1
	GLCMD glDisable, 1
	GLCMD glViewport, 4
	GLCMD glScissor, 4
	GLCMD glDepthRange, 4
	GLCMD glDepthMask, 1
	GLCMD glDepthFunc, 1
	GLCMD glCullFace, 1
	GLCMD glFrontFace, 1
	GLCMD glStencilMask, 1
	GLCMD glStencilMaskSeparate, 2
	GLCMD glStencilFunc, 3
	GLCMD glStencilOp, 3
	GLCMD glAlphaFunc, 2
	GLCMD glBlendFunc, 2
	GLCMD glBlendFuncSeparate, 4
	GLCMD glBlendEquation, 1
	GLCMD glColorMask, 4
	GLCMD glPolygonOffset, 2
	GLCMD glClear, 1
	GLCMD glClearColor, 4
	GLCMD glClearDepth, 2
	GLCMD glBindFramebufferEXT, 2
	GLCMD glFramebufferTexture2DEXT, 5
	GLCMD glFramebufferRenderbufferEXT, 4
	GLCMD glEnableVertexAttribArray, 1, glEnableVertexAttribArrayARB
	GLCMD glDisableVertexAttribArray, 1, glDisableVertexAttribArrayARB

# The bound buffers decide whether a pointer is an offset into a buffer or client
# memory, which the program may change right after the call. So the stubs keep
# track of them, and draw calls wait only when they read nothing but buffers.
	GLSTUB glBindBuffer
	GLPUT 2
	movl 4(%esp), %eax
	movl 8(%esp), %edx
	testl %edx, %edx
	jnz  1f
	decl %edx			# none
1:	cmpl $0x8892, %eax		# GL_ARRAY_BUFFER
	jne  2f
	R movl %edx, GLR_ABUF
	ret
2:	cmpl $0x8893, %eax		# GL_ELEMENT_ARRAY_BUFFER, part of the VAO
	jne  3f
	R movl %edx, GLR_EBUF
	R movl GLR_VAO, %eax
	cmpl $GLR_NVAO, %eax
	jae  3f
	R movl %edx, GLR_VAO_EBUF(,%eax,4)
3:	ret
	GLSTUB_END glBindBuffer, glBindBufferARB

	GLSTUB glBindVertexArrayAPPLE
	GLPUT 1
	R movl %eax, GLR_VAO
	xorl %edx, %edx
	cmpl $GLR_NVAO, %eax
	jae  1f
	R movl GLR_VAO_EBUF(,%eax,4), %edx
1:	R movl %edx, GLR_EBUF
	ret
	GLSTUB_END glBindVertexArrayAPPLE

	GLSTUB glVertexAttribPointer
	R movl GLR_ABUF, %eax
	incl %eax
	cmpl $1, %eax			# none or unknown: the host has to know of it
	jbe  _g32_glVertexAttribPointer_slow
	GLPUT 6
	ret
	GLSTUB_END glVertexAttribPointer, glVertexAttribPointerARB

	GLSTUB glDrawArrays
	R movl GLR_CLIENT, %eax
	testl %eax, %eax
	jnz  _g32_glDrawArrays_slow
	GLPUT 3
	ret
	GLSTUB_END glDrawArrays

	.macro GLDRAWEL name, n
	GLSTUB \name
	R movl GLR_CLIENT, %eax
	testl %eax, %eax
	jnz  _g32_\name\()_slow
	R movl GLR_EBUF, %eax
	incl %eax
	cmpl $1, %eax
	jbe  _g32_\name\()_slow
	GLPUT \n
	ret
	GLSTUB_END \name
	.endm
	GLDRAWEL glDrawElements, 4
	GLDRAWEL glDrawRangeElements, 6

	.pushsection __DATA,__glr_rel
_glr_rel_end:
	.popsection
	.pushsection __DATA,__glr_cmd
_glr_cmd_end:
	.popsection

	.code64
	.p2align 12
_t_dispatch:	.quad 0
_t_tsd_off:	.quad 0
_t_cs32:	.word 0
_t_ds32:	.word 0x23
_t_end:
