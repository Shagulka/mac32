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

# Data the fast paths use sits at addresses not known here. An instruction that
# uses such data goes through one of the macros below, which list its address field
# (always the last four bytes: write "(,%eax)", as "(%eax)" may get a one-byte one)
# for cpu_reloc to add the base to.
	.pushsection __DATA,__t_rel
	.globl _t_rel, _t_rel_end
	.p2align 2
_t_rel:
	.popsection
	.macro REL base, insn:vararg
	\insn
77:	.pushsection __DATA,__t_rel
	.long 77b - 4 - _t_start, \base
	.popsection
	.endm
	.macro R insn:vararg			# the OpenGL ring's control block (GLR_*)
	REL 0, \insn
	.endm
	.macro K insn:vararg			# constants (K_*), at _t_const
	REL 1, \insn
	.endm

# Which thread is this? 32-bit code has no thread register under Rosetta, but esp
# tells: a table has the guest's pthread_t for every 4 KB page of the stacks mac32
# made, and 0 for the rest of the address space (a program's own coroutine stacks).
	.macro SELF reg
	movl %esp, \reg
	shrl $12, \reg
	REL 2, movl 0(,\reg,4), \reg
	.endm

# Compiler-rt helpers. ebp bit 0 selects remainder, bit 1 signed input,
# bit 31 the sign of the result. The absolute values fit in unsigned pairs
# even for INT64_MIN. The divl instruction also preserves the zero trap.
FAST _g32_udivdi3
	xorl %ecx, %ecx
	jmp Ldivide
FAST _g32_umoddi3
	movl $1, %ecx
	jmp Ldivide
FAST _g32_divdi3
	movl $2, %ecx
	jmp Ldivide
FAST _g32_moddi3
	movl $3, %ecx
Ldivide:
	pushl %ebp
	pushl %ebx
	pushl %edi
	pushl %esi
	movl %ecx, %ebp
	movl 20(%esp), %eax
	movl 24(%esp), %edx
	movl 28(%esp), %esi
	movl 32(%esp), %edi
	testl $2, %ebp
	jz Lunsigned
	testl %edx, %edx
	jns 1f
	negl %eax
	adcl $0, %edx
	negl %edx
	xorl $0x80000000, %ebp
1:	testl %edi, %edi
	jns Lunsigned
	negl %esi
	adcl $0, %edi
	negl %edi
	testl $1, %ebp
	jnz Lunsigned
	xorl $0x80000000, %ebp
Lunsigned:
	testl %edi, %edi
	jnz Lwide
	# Narrow divisor. Divide the high limb only if the quotient may overflow.
	xorl %ebx, %ebx
	cmpl %esi, %edx
	jb 1f
	movl %eax, %ecx
	movl %edx, %eax
	xorl %edx, %edx
	divl %esi
	movl %eax, %ebx
	movl %ecx, %eax
1:	divl %esi
	testl $1, %ebp
	jz Lquotient
	movl %edx, %eax
	xorl %edx, %edx
	jmp Lsign
Lwide:
	# Align the leading bits, then subtract down to shift zero (<=32 steps).
	xorl %ebx, %ebx
	cmpl %edi, %edx
	jb Ldone
	bsrl %edi, %ebx
	bsrl %edx, %ecx
	subl %ebx, %ecx
	xorl %ebx, %ebx
	shldl %cl, %esi, %edi
	shll %cl, %esi
1:	addl %ebx, %ebx
	cmpl %edi, %edx
	jb 3f
	ja 2f
	cmpl %esi, %eax
	jb 3f
2:	subl %esi, %eax
	sbbl %edi, %edx
	incl %ebx
3:	shrdl $1, %edi, %esi
	shrl $1, %edi
	decl %ecx
	jns 1b
Ldone:
	testl $1, %ebp
	jnz Lsign
	movl %ebx, %eax
	xorl %ebx, %ebx
Lquotient:
	movl %ebx, %edx
Lsign:
	testl %ebp, %ebp
	jns 1f
	negl %eax
	adcl $0, %edx
	negl %edx
1:	popl %esi
	popl %edi
	popl %ebx
	popl %ebp
	ret

# See struct hdr in lowmem.c. One cache line of exchange slots per small class,
# never a linked list: no stale next pointer or ABA on concurrent reuse.
# REL 3 addresses a page-aligned array. (cls-1)*64 selects the line.
FAST _g32_malloc_size
	movl 4(%esp), %ecx
	xorl %eax, %eax
	testl %ecx, %ecx
	jz 1f
	cmpl $0x6d616c6c, -8(%ecx)
	jne 1f
	movl -16(%ecx), %eax
1:	ret

FAST _g32_malloc
	movl 4(%esp), %ecx
	decl %ecx
	cmpl $255, %ecx
	ja _g32_malloc_slow
	andl $0xf0, %ecx
	REL 3, leal 0(,%ecx,4), %ecx
1:	cmpl $0, (%ecx)			# don't lock empty slots
	je 2f
	xorl %eax, %eax
	xchgl %eax, (%ecx)
	testl %eax, %eax
	jnz 3f
2:	addl $4, %ecx
	testl $63, %ecx
	jnz 1b
	jmp _g32_malloc_slow
3:	movl $0x6d616c6c, -8(%eax)
	ret
SLOW _g32_malloc_slow

FAST _g32_free
	movl 4(%esp), %edx
	testl %edx, %edx
	jz 1f
	cmpl $0x6d616c6c, -8(%edx)
	jne _g32_free_slow
	movl -12(%edx), %ecx
	decl %ecx
	cmpl $15, %ecx
	ja _g32_free_slow
	shll $4, %ecx
	REL 3, leal 0(,%ecx,4), %ecx
	movl $0, -8(%edx)
2:	cmpl $0, (%ecx)
	jne 3f
	xorl %eax, %eax
	lock cmpxchgl %edx, (%ecx)
	je 1f				# published: never touch the block again
3:	addl $4, %ecx
	testl $63, %ecx
	jnz 2b
	movl $0x6d616c6c, -8(%edx)
	jmp _g32_free_slow
1:	ret
SLOW _g32_free_slow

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

# ---- float trigonometry --------------------------------------------------------
# Computed in double precision and rounded once: at most 1 ulp from macOS's libm for
# every float (checked them all; atan2f, a sample of pairs). Everything is a packed operation, although only the low half
# matters: under Rosetta a scalar one costs an extra instruction to keep the upper
# half. The polynomials are minimax fits (relative error below 2^-31).
#
# r = x - n*pi/2, |r| <= pi/4, in xmm0 and n in eax. pi/2 is split so that n*HI is
# exact. Larger |x|, infinities and NaNs go to the host.
	.set TRIG_MAX, 0x4b000000		# 2^23
	.set K_SIN, 0			# a row of 64 bytes for each quadrant
	.set K_SC, 256			# the same coefficients in pairs, [sin, cos]
	.set K_ASIN, 320
	.set K_ATAN, 416
	.set K_2OPI, 512			# 2/pi
	.set K_ROUND, 528			# 1.5 * 2^52
	.set K_PIO2_HI, 544			# pi/2, the first 30 bits
	.set K_PIO2_LO, 560			# and the rest
	.set K_ONE, 576
	.set K_ONES, 592
	.set K_HALF, 608
	.set K_ABS, 624
	.set K_SIGN, 640
	.set K_PI, 656
	.set K_PIO2, 672
	.set K_PIO4, 688
	.set K_TANPI8, 704			# tan(pi/8)
	.set K_OCT, 720			# x < 0, then |y| > |x|: sign and offset
	.set K_SCSIGN, 784			# signs of [sin r, cos r] for each quadrant, floats
	.macro REDUCE slow
	movl 4(%esp), %eax
	movss 4(%esp), %xmm0
	andl $0x7fffffff, %eax
	cmpl $TRIG_MAX, %eax
	ja   \slow
	cvtps2pd %xmm0, %xmm0
	K movapd K_2OPI, %xmm1
	mulpd %xmm0, %xmm1
	K addpd K_ROUND, %xmm1			# n is now in the low bits
	movd %xmm1, %eax
	K subpd K_ROUND, %xmm1
	movapd %xmm1, %xmm2
	K mulpd K_PIO2_HI, %xmm1
	K mulpd K_PIO2_LO, %xmm2
	subpd %xmm1, %xmm0
	subpd %xmm2, %xmm0
	.endm

# sin(r + (eax + add)*pi/2) to st(0). K_SIN has a row for each quadrant: the coefficients of
# sin or cos, and a mask and a sign that make the leading factor r, 1, -r or -1.
	.macro SINQ add
	.if \add
	addl $\add, %eax
	.endif
	andl $3, %eax
	shll $6, %eax
	movapd %xmm0, %xmm1
	mulpd %xmm1, %xmm1			# z = r*r
	K movsd K_SIN+24(,%eax), %xmm2
	mulpd %xmm1, %xmm2
	K movsd K_SIN+16(,%eax), %xmm3
	addpd %xmm3, %xmm2
	mulpd %xmm1, %xmm2
	K movsd K_SIN+8(,%eax), %xmm3
	addpd %xmm3, %xmm2
	mulpd %xmm1, %xmm2
	K movsd K_SIN+0(,%eax), %xmm3
	addpd %xmm3, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ONE, %xmm2
	K andpd K_SIN+32(,%eax), %xmm0
	K xorpd K_SIN+48(,%eax), %xmm0
	mulpd %xmm2, %xmm0
	cvtpd2ps %xmm0, %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
	.endm

FAST _g32_sinf
	REDUCE _g32_sinf_slow
	SINQ 0
SLOW _g32_sinf_slow
FAST _g32_cosf
	REDUCE _g32_cosf_slow
	SINQ 1					# cos x = sin(x + pi/2)
SLOW _g32_cosf_slow

# xmm2 = [sin r, cos r], from r in xmm0
	.macro SINCOS
	unpcklpd %xmm0, %xmm0
	movapd %xmm0, %xmm1
	mulpd %xmm1, %xmm1
	K movapd K_SC+48, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_SC+32, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_SC+16, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_SC+0, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ONES, %xmm2
	K movhpd K_ONES, %xmm0			# [r, 1]
	mulpd %xmm0, %xmm2
	.endm

# void __sincosf(float x, float *s, float *c)
FAST _g32___sincosf
	REDUCE _g32___sincosf_slow
	movl %eax, %edx
	SINCOS
	andl $3, %edx
	cvtpd2ps %xmm2, %xmm2
	K movq K_SCSIGN(,%edx,8), %xmm1
	xorps %xmm1, %xmm2
	movl 8(%esp), %eax			# where sin r and cos r go
	movl 12(%esp), %ecx
	testb $1, %dl
	jz   1f
	xchgl %eax, %ecx
1:	pshufd $0x55, %xmm2, %xmm1
	movss %xmm2, (%eax)
	movss %xmm1, (%ecx)
	ret
SLOW _g32___sincosf_slow

FAST _g32_tanf
	REDUCE _g32_tanf_slow
	movl %eax, %edx
	SINCOS
	movapd %xmm2, %xmm1
	unpckhpd %xmm1, %xmm1			# cos r
	testb $1, %dl
	jnz  1f
	divpd %xmm1, %xmm2
	cvtpd2ps %xmm2, %xmm2
	movss %xmm2, 4(%esp)
	flds 4(%esp)
	ret
1:	K xorpd K_SIGN, %xmm1			# tan(r + pi/2) = -cos r / sin r
	unpcklpd %xmm2, %xmm2
	divpd %xmm2, %xmm1
	cvtpd2ps %xmm1, %xmm1
	movss %xmm1, 4(%esp)
	flds 4(%esp)
	ret
SLOW _g32_tanf_slow

# xmm2 = 1 + z*P(z) = asin(sqrt z)/sqrt z, from z in xmm1 (0 to 1/4)
	.macro ASINPOLY
	K movapd K_ASIN+80, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ASIN+64, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ASIN+48, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ASIN+32, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ASIN+16, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ASIN+0, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ONE, %xmm2
	.endm
# xmm0 = 2 asin(sqrt((1-|x|)/2)) = acos |x|, from x in xmm0
	.macro ACOSBIG
	K andpd K_ABS, %xmm0
	K movapd K_ONE, %xmm1
	subpd %xmm0, %xmm1
	K mulpd K_HALF, %xmm1
	sqrtpd %xmm1, %xmm0
	ASINPOLY
	mulpd %xmm2, %xmm0
	addpd %xmm0, %xmm0
	.endm

FAST _g32_acosf
	movl 4(%esp), %eax
	movss 4(%esp), %xmm0
	movl %eax, %edx
	andl $0x7fffffff, %eax
	cvtps2pd %xmm0, %xmm0
	cmpl $0x3f000000, %eax			# 1/2
	ja   1f
	movapd %xmm0, %xmm1
	mulpd %xmm1, %xmm1
	ASINPOLY
	mulpd %xmm2, %xmm0
	K movapd K_PIO2, %xmm1
	subpd %xmm0, %xmm1
	cvtpd2ps %xmm1, %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
1:	cmpl $0x3f800000, %eax			# outside [-1, 1], or a NaN
	ja   _g32_acosf_slow
	ACOSBIG
	testl %edx, %edx
	jns  2f
	K movapd K_PI, %xmm1
	subpd %xmm0, %xmm1
	movapd %xmm1, %xmm0
2:	cvtpd2ps %xmm0, %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
SLOW _g32_acosf_slow

FAST _g32_asinf
	movl 4(%esp), %eax
	movss 4(%esp), %xmm0
	movl %eax, %edx
	andl $0x7fffffff, %eax
	cvtps2pd %xmm0, %xmm0
	cmpl $0x3f000000, %eax
	ja   1f
	movapd %xmm0, %xmm1
	mulpd %xmm1, %xmm1
	ASINPOLY
	mulpd %xmm2, %xmm0
	cvtpd2ps %xmm0, %xmm0
	movss %xmm0, 4(%esp)
	flds 4(%esp)
	ret
1:	cmpl $0x3f800000, %eax
	ja   _g32_asinf_slow
	ACOSBIG
	K movapd K_PIO2, %xmm1
	subpd %xmm0, %xmm1
	cvtpd2ps %xmm1, %xmm0
	movss %xmm0, 4(%esp)
	andl $0x80000000, %edx
	orl  %edx, 4(%esp)
	flds 4(%esp)
	ret
SLOW _g32_asinf_slow

# float atan2f(float y, float x). With a and b the smaller and the larger of |x| and
# |y|: atan(a/b), or pi/4 + atan((a-b)/(a+b)) above tan(pi/8), then the octant.
# Zeros, infinities and NaNs go to the host.
FAST _g32_atan2f
	movl 4(%esp), %eax
	movl 8(%esp), %ecx
	andl $0x7fffffff, %eax
	andl $0x7fffffff, %ecx
	leal -1(%eax), %edx
	cmpl $0x7f7fffff, %edx
	jae  _g32_atan2f_slow
	leal -1(%ecx), %edx
	cmpl $0x7f7fffff, %edx
	jae  _g32_atan2f_slow
	xorl %edx, %edx
	cmpl %ecx, %eax
	jbe  1f
	xchgl %eax, %ecx
	movl $16, %edx				# |y| > |x|
1:	movd %eax, %xmm0
	movd %ecx, %xmm1
	cvtps2pd %xmm0, %xmm0			# a
	cvtps2pd %xmm1, %xmm1			# b
	K movapd K_TANPI8, %xmm2
	mulpd %xmm1, %xmm2
	xorps %xmm4, %xmm4
	ucomisd %xmm2, %xmm0
	jbe  2f
	movapd %xmm0, %xmm3
	subpd %xmm1, %xmm0
	addpd %xmm3, %xmm1
	K movapd K_PIO4, %xmm4
2:	unpcklpd %xmm0, %xmm0
	unpcklpd %xmm1, %xmm1
	divpd %xmm1, %xmm0
	movapd %xmm0, %xmm1
	mulpd %xmm1, %xmm1
	K movapd K_ATAN+80, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ATAN+64, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ATAN+48, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ATAN+32, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ATAN+16, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ATAN+0, %xmm2
	mulpd %xmm1, %xmm2
	K addpd K_ONE, %xmm2
	mulpd %xmm2, %xmm0
	addpd %xmm4, %xmm0
	movl 8(%esp), %eax
	shrl $31, %eax
	shll $5, %eax
	orl  %edx, %eax				# K_OCT row: [sign, offset]
	K movsd K_OCT+0(,%eax), %xmm1
	xorpd %xmm1, %xmm0
	K movsd K_OCT+8(,%eax), %xmm1
	addpd %xmm1, %xmm0
	movl 4(%esp), %eax
	andl $0x80000000, %eax
	cvtpd2ps %xmm0, %xmm0
	movss %xmm0, 4(%esp)
	orl  %eax, 4(%esp)
	flds 4(%esp)
	ret
SLOW _g32_atan2f_slow

# ---- pthread mutexes -----------------------------------------------------------
# pthread.c describes the lock word. Done here: taking a free lock, taking a
# recursive one again, and giving back a lock that nobody waits for. The host does the
# rest: waiting, waking, error checking, first use.
	.set MTX_NORMAL, 0x32aaaba7
	.set MTX_RECURSIVE, 0x32aaaba2
	.set MTX_STATE, 4			# 0 free, else the holder, + 1 if threads wait
	.set MTX_COUNT, 8			# how often a recursive one was taken again
	.set MTX_HELD, 2			# the holder of a normal mutex: just "someone"
	.set COND_SIG, 0x4d334358
	.set COND_WAITERS, 4

	.macro MTXLOCK busy, slow
	movl 4(%esp), %ecx
	cmpl $MTX_RECURSIVE, (%ecx)
	jne  2f
	SELF %edx
	testl %edx, %edx
	jz   \slow
	movl MTX_STATE(%ecx), %eax
	xorl %edx, %eax
	cmpl $1, %eax
	jbe  3f					# this thread has it already
1:	xorl %eax, %eax
	lock cmpxchgl %edx, MTX_STATE(%ecx)
	jne  \busy
	ret
2:	cmpl $MTX_NORMAL, (%ecx)
	movl $MTX_HELD, %edx
	je   1b
	jmp  \slow
3:	incl MTX_COUNT(%ecx)
	xorl %eax, %eax
	ret
	.endm

FAST _g32_pthread_mutex_lock
	MTXLOCK _g32_pthread_mutex_lock_slow, _g32_pthread_mutex_lock_slow
SLOW _g32_pthread_mutex_lock_slow

FAST _g32_pthread_mutex_trylock
	MTXLOCK 9f, _g32_pthread_mutex_trylock_slow
9:	movl $16, %eax				# EBUSY
	ret
SLOW _g32_pthread_mutex_trylock_slow

# OpenGL calls this thread left in the ring must run before another thread can take
# the lock, so then the host does it.
FAST _g32_pthread_mutex_unlock
	movl %esp, %eax
	movl 4(%esp), %ecx
	R subl GLR_WIN, %eax
	cmpl $GLR_WINDOW, %eax
	jb   4f
1:	cmpl $MTX_RECURSIVE, (%ecx)
	jne  2f
	SELF %eax
	testl %eax, %eax
	jz   _g32_pthread_mutex_unlock_slow
	cmpl %eax, MTX_STATE(%ecx)
	jne  _g32_pthread_mutex_unlock_slow
	movl MTX_COUNT(%ecx), %edx
	subl $1, %edx
	jae  3f
	xorl %edx, %edx
	lock cmpxchgl %edx, MTX_STATE(%ecx)
	jne  _g32_pthread_mutex_unlock_slow	# someone began to wait
	xorl %eax, %eax
	ret
2:	cmpl $MTX_NORMAL, (%ecx)
	jne  _g32_pthread_mutex_unlock_slow
	movl $MTX_HELD, %eax
	xorl %edx, %edx
	lock cmpxchgl %edx, MTX_STATE(%ecx)
	jne  _g32_pthread_mutex_unlock_slow
	xorl %eax, %eax
	ret
3:	movl %edx, MTX_COUNT(%ecx)
	xorl %eax, %eax
	ret
4:	R movl GLR_WR, %eax
	R cmpl GLR_BASE, %eax
	je   1b
SLOW _g32_pthread_mutex_unlock_slow

# nobody waits: nothing to do
	.macro CONDWAKE name
FAST _g32_\name
	movl 4(%esp), %ecx
	cmpl $COND_SIG, (%ecx)
	jne  _g32_\name\()_slow
	movl COND_WAITERS(%ecx), %eax
	testl %eax, %eax
	jnz  _g32_\name\()_slow
	ret
SLOW _g32_\name\()_slow
	.endm
	CONDWAKE pthread_cond_signal
	CONDWAKE pthread_cond_broadcast

FAST _g32_pthread_self
	SELF %eax
	testl %eax, %eax
	jz   _g32_pthread_self_slow
	ret
SLOW _g32_pthread_self_slow

# ---- OpenGL command ring -------------------------------------------------------
# The commonest void OpenGL calls are written to a buffer here and run in one go
# by gl_ring.c at the thread's next host call. What cannot wait takes the SLOW
# jump to the ordinary host stub, which runs the waiting commands first, so the
# order never changes. gl_ring.c explains when the ring may be used.
#
# A command: [opcode | size in dwords << 16][the call's arguments][array data].
# struct glr in gl_ring.c is the control block; instructions reach it through R.
	.set GLR_WR, 0			# where the next command goes
	.set GLR_END, 4			# the last place a command of any size fits
	.set GLR_WIN, 8			# lowest esp of the 8 MB in which the owner runs
	.set GLR_CLIENT, 12		# not 0: vertex arrays may be in client memory
	.set GLR_ABUF, 16		# bound buffers: a name, 0 unknown, -1 none
	.set GLR_EBUF, 20
	.set GLR_VAO, 24		# bound vertex array object, or -1 unknown
	.set GLR_BASE, 28		# GLR_WR when nothing is waiting
	.set GLR_VAO_EBUF, 64		# GLR_EBUF of each vertex array object
	.set GLR_NVAO, 4096
	.set GLR_WINDOW, 8 << 20
	.set GLR_MAX_COUNT, 256		# largest array count; glr.end leaves room for it

	.pushsection __DATA,__glr_cmd
	.globl _glr_cmd, _glr_cmd_end
	.p2align 3
_glr_cmd:
	.popsection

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

	.pushsection __DATA,__t_rel
_t_rel_end:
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
	.p2align 6
	.globl _t_const
_t_const:				# K_SIN and the rest, in the order of their .set lines
	.quad 0xbfc5555554c6ffac, 0x3f8111108690af89
	.quad 0xbf2a00f7e144acce, 0x3ec6cd1b085982e1
	.quad 0xffffffffffffffff, 0
	.quad 0, 0
	.quad 0xbfdffffffcb7818b, 0x3fa55553c74be199
	.quad 0xbf56c07efe1bf8db, 0x3ef9916436cd7bc6
	.quad 0, 0
	.quad 0x3ff0000000000000, 0
	.quad 0xbfc5555554c6ffac, 0x3f8111108690af89
	.quad 0xbf2a00f7e144acce, 0x3ec6cd1b085982e1
	.quad 0xffffffffffffffff, 0
	.quad 0x8000000000000000, 0
	.quad 0xbfdffffffcb7818b, 0x3fa55553c74be199
	.quad 0xbf56c07efe1bf8db, 0x3ef9916436cd7bc6
	.quad 0, 0
	.quad 0xbff0000000000000, 0
	.quad 0xbfc5555554c6ffac, 0xbfdffffffcb7818b
	.quad 0x3f8111108690af89, 0x3fa55553c74be199
	.quad 0xbf2a00f7e144acce, 0xbf56c07efe1bf8db
	.quad 0x3ec6cd1b085982e1, 0x3ef9916436cd7bc6
	.quad 0x3fc55554c5fb7045, 0x3fc55554c5fb7045
	.quad 0x3fb33387c98e68e2, 0x3fb33387c98e68e2
	.quad 0x3fa6caed2df05cdf, 0x3fa6caed2df05cdf
	.quad 0x3fa049199e7e32ab, 0x3fa049199e7e32ab
	.quad 0x3f8d92017d69e301, 0x3f8d92017d69e301
	.quad 0x3fa3355985f9652b, 0x3fa3355985f9652b
	.quad 0xbfd555554c5f11fd, 0xbfd555554c5f11fd
	.quad 0x3fc99991892126b8, 0x3fc99991892126b8
	.quad 0xbfc247ed895e74c9, 0xbfc247ed895e74c9
	.quad 0x3fbc463cea637dba, 0x3fbc463cea637dba
	.quad 0xbfb5b2f13a119b21, 0xbfb5b2f13a119b21
	.quad 0x3fa849d5f650e1c4, 0x3fa849d5f650e1c4
	.quad 0x3fe45f306dc9c883, 0x3fe45f306dc9c883
	.quad 0x4338000000000000, 0x4338000000000000
	.quad 0x3ff921fb54000000, 0x3ff921fb54000000
	.quad 0x3e110b4611a62633, 0x3e110b4611a62633
	.quad 0x3ff0000000000000, 0
	.quad 0x3ff0000000000000, 0x3ff0000000000000
	.quad 0x3fe0000000000000, 0x3fe0000000000000
	.quad 0x7fffffffffffffff, 0x7fffffffffffffff
	.quad 0x8000000000000000, 0x8000000000000000
	.quad 0x400921fb54442d18, 0x400921fb54442d18
	.quad 0x3ff921fb54442d18, 0x3ff921fb54442d18
	.quad 0x3fe921fb54442d18, 0x3fe921fb54442d18
	.quad 0x3fda827999fcef34, 0x3fda827999fcef34
	.quad 0, 0
	.quad 0x8000000000000000, 0x3ff921fb54442d18
	.quad 0x8000000000000000, 0x400921fb54442d18
	.quad 0, 0x3ff921fb54442d18
	.quad 0, 0x0000000080000000
	.quad 0x8000000080000000, 0x8000000000000000
_t_end:
