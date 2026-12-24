#ifdef CONSTRUCTOR
volatile int ran;
__attribute__((constructor)) static void constructor(void) {
    ran += 7;
}
#endif

#ifdef START
extern volatile int ran;
typedef void (*Constructor)(void);
extern Constructor __init_array_start[], __init_array_end[];

__attribute__((force_align_arg_pointer)) void _start(void) {
    for (Constructor *c = __init_array_start; c != __init_array_end; c++) (*c)();
    long code = ran;
    __asm__ volatile("syscall" : : "a"(60L), "D"(code) : "rcx", "r11");
    __builtin_unreachable();
}
#endif
