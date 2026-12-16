/*
 * blink.c -- smallest useful HCS08 program for the SDCC s08 port.
 *
 * Disables the COP watchdog, then toggles one port pin a few times a second.
 * Point LED_DATA / LED_DDR / LED_MASK at a pin that drives an LED (or a scope
 * probe) on YOUR board before flashing: the default, PTB0, is only an example.
 *
 * Build: the NXP Toolkit Compiler tab (port s08, preset MC9S08AW16 or AW60), or
 * ./build.sh in this folder.
 */
#include "mc9s08aw.h"

#define LED_DATA  PTBD
#define LED_DDR   PTBDD
#define LED_MASK  0x01          /* bit 0 */

/* NVOPT (0xFFBF) is copied into FOPT at reset. SEC01:SEC00 = 1:0 means "not
 * secured". An erased byte (0xFF) SECURES the part, and the NXP Toolkit flash
 * engine refuses such images, so every image should set it explicitly.
 * 0x7E = KEYEN 0 (no backdoor key), FNORED 1 (no vector redirection), unsecured. */
__at(0xFFBF) const unsigned char NVOPT_INIT = 0x7E;

/* Crude busy-wait, roughly 0.1-0.3 s at the default post-reset bus clock. */
static void delay(void)
{
    volatile unsigned int i;
    for (i = 0; i < 40000U; i++) {
    }
}

void main(void)
{
    SOPT = SOPT_BKGDPE;          /* COP off, STOP off, BDM pin kept enabled */
    LED_DDR |= LED_MASK;         /* pin = output */

    for (;;) {
        LED_DATA ^= LED_MASK;
        delay();
    }
}
