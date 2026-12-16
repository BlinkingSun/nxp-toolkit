/* Minimal 8051 (mcs51) sample for NXP Toolkit's Compiler tab. */
#include <stdint.h>

__sfr __at (0x90) P1;   /* Port 1 */

void delay(uint16_t n) {
    while (n--) { __asm nop __endasm; }
}

void main(void) {
    for (;;) {
        P1 = 0xFF;
        delay(50000);
        P1 = 0x00;
        delay(50000);
    }
}
