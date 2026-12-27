# Mode switches between 64-bit host code and 32-bit guest code.
# Everything from _t_start to _t_end is copied into a page below 4 GB, so
# addresses the 32-bit side uses fit in 32 bits. Position-independent only.
#
# Rosetta facts (see docs/journal.md): enter 32-bit mode with iretq to an LDT code
# selector; leave with a far return to 0x2b. ljmp from 64-bit mode does not
# switch modes.

	.text
	.globl _t_start, _t_end, _t_call32, _t_hostcall32
	.globl _t_cs32, _t_ds32, _t_tsd_off, _t_dispatch
	.globl _g32_tolower, _g32_toupper, _g32_memcmp, _g32_memcpy, _g32_memset, _g32_memmove
	.globl _g32_strlen, _g32_strcmp, _g32_strncmp, _g32_strchr, _g32_strcpy, _g32_fpclassifyf
	.globl _g32_sinf, _g32_cosf, _g32_sqrtf, _g32_fabsf, _g32_floorf, _g32_ceilf, _g32_atan2f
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

	movzwl _t_ds32(%rip), %eax
	mov  %ax, %ds
	mov  %ax, %es
	pushq %rax			# ss
	pushq %rsi			# esp
	pushfq
	movzwl _t_cs32(%rip), %eax
	pushq %rax			# cs
	pushq %rdi			# eip
	iretq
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
	mov  %rbx, %rsp
	movzwl _t_ds32(%rip), %ecx
	pushq %rcx			# ss
	pushq %rbx			# esp
	pushfq
	movzwl _t_cs32(%rip), %ecx
	pushq %rcx			# cs
	pushq %r8			# eip
	iretq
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

# ---- Fast 32-bit in-guest libc/math routines (zero 32->64 mode switch) ------
	.p2align 4
_g32_tolower:
	movl 4(%esp), %eax
	leal -65(%eax), %ecx
	cmpl $26, %ecx
	jae  1f
	addl $32, %eax
1:	ret

	.p2align 4
_g32_toupper:
	movl 4(%esp), %eax
	leal -97(%eax), %ecx
	cmpl $26, %ecx
	jae  1f
	subl $32, %eax
1:	ret

	.p2align 4
_g32_memcmp:
	pushl %esi
	pushl %edi
	movl 12(%esp), %esi
	movl 16(%esp), %edi
	movl 20(%esp), %ecx
	movl %ecx, %edx
	shrl $2, %ecx
	jz   2f
1:	movl (%esi), %eax
	cmpl (%edi), %eax
	jne  4f
	addl $4, %esi
	addl $4, %edi
	decl %ecx
	jnz  1b
2:	andl $3, %edx
	jz   5f
	movl %edx, %ecx
	jmp  3f
4:	movl $4, %ecx
3:	movzbl (%esi), %eax
	movzbl (%edi), %edx
	subl %edx, %eax
	jnz  6f
	incl %esi
	incl %edi
	decl %ecx
	jnz  3b
5:	xorl %eax, %eax
6:	popl %edi
	popl %esi
	ret

	.p2align 4
_g32_memcpy:
	pushl %esi
	pushl %edi
	movl 12(%esp), %edi
	movl 16(%esp), %esi
	movl 20(%esp), %ecx
	movl %edi, %eax
	movl %ecx, %edx
	shrl $2, %ecx
	cld
	rep  movsl
	movl %edx, %ecx
	andl $3, %ecx
	rep  movsb
	popl %edi
	popl %esi
	ret

	.p2align 4
_g32_memset:
	pushl %edi
	movl 8(%esp), %edi
	movzbl 12(%esp), %eax
	imull $0x01010101, %eax, %eax
	movl 16(%esp), %ecx
	movl %edi, %edx
	pushl %ecx
	shrl $2, %ecx
	cld
	rep  stosl
	popl %ecx
	andl $3, %ecx
	rep  stosb
	movl %edx, %eax
	popl %edi
	ret

	.p2align 4
_g32_strlen:
	pushl %edi
	movl 8(%esp), %edi
	xorl %eax, %eax
	movl $-1, %ecx
	cld
	repne scasb
	notl %ecx
	decl %ecx
	movl %ecx, %eax
	popl %edi
	ret

	.p2align 4
_g32_strcmp:
	movl 4(%esp), %ecx
	movl 8(%esp), %edx
1:	movzbl (%ecx), %eax
	cmpb (%edx), %al
	jne  2f
	testb %al, %al
	jz   3f
	incl %ecx
	incl %edx
	jmp  1b
2:	movzbl (%edx), %edx
	subl %edx, %eax
3:	ret

	.p2align 4
_g32_fpclassifyf:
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

	.p2align 4
_g32_sinf:
	flds 4(%esp)
	fsin
	fnstsw %ax
	testb $4, %ah
	jnz  1f
	ret
1:	fldpi
	fadd %st(0), %st(0)
	fxch %st(1)
2:	fprem1
	fnstsw %ax
	testb $4, %ah
	jnz  2b
	fstp %st(1)
	fsin
	ret

	.p2align 4
_g32_cosf:
	flds 4(%esp)
	fcos
	fnstsw %ax
	testb $4, %ah
	jnz  1f
	ret
1:	fldpi
	fadd %st(0), %st(0)
	fxch %st(1)
2:	fprem1
	fnstsw %ax
	testb $4, %ah
	jnz  2b
	fstp %st(1)
	fcos
	ret

	.p2align 4
_g32_sqrtf:
	flds 4(%esp)
	fsqrt
	ret

	.p2align 4
_g32_fabsf:
	flds 4(%esp)
	fabs
	ret

	.p2align 4
_g32_floorf:
	subl $8, %esp
	fnstcw (%esp)
	movzwl (%esp), %eax
	andw $0xf3ff, %ax
	orw  $0x0400, %ax
	movw %ax, 4(%esp)
	fldcw 4(%esp)
	flds 12(%esp)
	frndint
	fldcw (%esp)
	addl $8, %esp
	ret

	.p2align 4
_g32_ceilf:
	subl $8, %esp
	fnstcw (%esp)
	movzwl (%esp), %eax
	andw $0xf3ff, %ax
	orw  $0x0800, %ax
	movw %ax, 4(%esp)
	fldcw 4(%esp)
	flds 12(%esp)
	frndint
	fldcw (%esp)
	addl $8, %esp
	ret

	.p2align 4
_g32_atan2f:
	flds 4(%esp)
	flds 8(%esp)
	fpatan
	ret

	.p2align 4
_g32_memmove:
	pushl %esi
	pushl %edi
	movl 12(%esp), %edi
	movl 16(%esp), %esi
	movl 20(%esp), %ecx
	movl %edi, %eax
	testl %ecx, %ecx
	jz   2f
	cmpl %esi, %edi
	je   2f
	jb   1f
	leal -1(%esi,%ecx), %esi
	leal -1(%edi,%ecx), %edi
	std
	rep  movsb
	cld
	jmp  2f
1:	movl %ecx, %edx
	shrl $2, %ecx
	cld
	rep  movsl
	movl %edx, %ecx
	andl $3, %ecx
	rep  movsb
2:	popl %edi
	popl %esi
	ret

	.p2align 4
_g32_strchr:
	movl 4(%esp), %eax
	movb 8(%esp), %dl
1:	movb (%eax), %cl
	cmpb %dl, %cl
	je   2f
	testb %cl, %cl
	jz   3f
	incl %eax
	jmp  1b
3:	xorl %eax, %eax
2:	ret

	.p2align 4
_g32_strncmp:
	pushl %ebx
	movl 8(%esp), %ecx
	movl 12(%esp), %edx
	movl 16(%esp), %ebx
	testl %ebx, %ebx
	jz   3f
1:	movzbl (%ecx), %eax
	cmpb (%edx), %al
	jne  2f
	testb %al, %al
	jz   3f
	incl %ecx
	incl %edx
	decl %ebx
	jnz  1b
3:	xorl %eax, %eax
	popl %ebx
	ret
2:	movzbl (%edx), %edx
	subl %edx, %eax
	popl %ebx
	ret

	.p2align 4
_g32_strcpy:
	pushl %ebx
	movl 8(%esp), %eax
	movl %eax, %edx
	movl 12(%esp), %ecx
1:	movb (%ecx), %bl
	movb %bl, (%edx)
	incl %ecx
	incl %edx
	testb %bl, %bl
	jnz  1b
	popl %ebx
	ret


	.code64
	.p2align 12
_t_dispatch:	.quad 0
_t_tsd_off:	.quad 0
_t_cs32:	.word 0
_t_ds32:	.word 0x23
_t_end:
