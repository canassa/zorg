struct entry { unsigned long long id, check; };
#define SECTION __attribute__((section("mixed"), used, aligned(8)))
static SECTION struct entry a = { ID, ~(unsigned long long)ID };
static SECTION struct entry b = { ID * 10, ~(unsigned long long)(ID * 10) };
