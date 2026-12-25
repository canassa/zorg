.text
.globl sizeOfArray
.type sizeOfArray, @function
sizeOfArray:
    movl $array@SIZE, %eax
    ret

.globl sizeOfArrayPlusTwo
.type sizeOfArrayPlusTwo, @function
sizeOfArrayPlusTwo:
    movl $array@SIZE+2, %eax
    ret
.section .note.GNU-stack, "", @progbits
