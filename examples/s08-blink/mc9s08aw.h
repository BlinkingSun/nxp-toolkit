/*
 * mc9s08aw.h -- minimal SDCC register definitions for the NXP/Freescale MC9S08AW
 *               family (AW16/AW32/AW48/AW60). Only what the blink example needs.
 *
 * SDCC idiom: a memory-mapped register is a `volatile unsigned char` placed at a
 * fixed address with __at(). Use bit masks, not bitfield unions (CodeWarrior's
 * `PTBD.Bits.PTBD0` style does not port: SDCC lays bitfields out differently).
 * Addresses are from the MC9S08AW60 data sheet memory map.
 */
#ifndef MC9S08AW_H
#define MC9S08AW_H

/* ---- Direct-page I/O ports (data + data direction) ---------------------- */
__at(0x0000) volatile unsigned char PTAD;   /* Port A data            */
__at(0x0001) volatile unsigned char PTADD;  /* Port A data direction  */
__at(0x0002) volatile unsigned char PTBD;   /* Port B data            */
__at(0x0003) volatile unsigned char PTBDD;  /* Port B data direction  */
__at(0x0004) volatile unsigned char PTCD;   /* Port C data            */
__at(0x0005) volatile unsigned char PTCDD;  /* Port C data direction  */
__at(0x0006) volatile unsigned char PTDD;   /* Port D data            */
__at(0x0007) volatile unsigned char PTDDD;  /* Port D data direction  */
__at(0x0008) volatile unsigned char PTED;   /* Port E data            */
__at(0x0009) volatile unsigned char PTEDD;  /* Port E data direction  */

/* ---- System control (high page) ----------------------------------------- */
__at(0x1800) volatile unsigned char SRS;    /* System reset status (write = feed COP)  */
__at(0x1802) volatile unsigned char SOPT;   /* System options (write once after reset) */

#define SOPT_COPE   0x80   /* COP watchdog enable (1 after reset)              */
#define SOPT_COPT   0x40   /* COP timeout select                               */
#define SOPT_STOPE  0x20   /* STOP instruction enable                          */
#define SOPT_BKGDPE 0x02   /* Background debug pin enable: keep 1 for BDM use  */

#endif /* MC9S08AW_H */
