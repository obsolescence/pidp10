/* kl10_an.c: AN20 ARPANET IMP interface for the KL10.

   Written in 2026 for the TENEX zoo (UTAH-20 on its simulated ARPANET).

   Permission is hereby granted, free of charge, to any person obtaining a
   copy of this software and associated documentation files (the "Software"),
   to deal in the Software without restriction, including without limitation
   the rights to use, copy, modify, merge, publish, distribute, sublicense,
   and/or sell copies of the Software, and to permit persons to whom the
   Software is furnished to do so, subject to the following conditions:

   The above copyright notice and this permission notice shall be included in
   all copies or substantial portions of the Software.

   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.

   The AN20 (also called AN10) is DEC's 1822 IMP interface for the KL10, as
   TOPS-20AN drives it (IMPANX.MAC, "IMP DRIVER FOR AN10 - R CLEMENTS",
   Release 3A and 4).  No hardware manual was at hand; everything here is
   read from that driver.

   Two I/O bus devices, ANI (520) for input and ANO (524) for output.

   CONO, both sides:
     1B18     clear error flags and "IMP was down"
     1B19     ANI only: reset the whole interface except the host ready line
     1B25     36-bit mode (else 32 bits: the left 32 bits of each word)
     1B26     busy: go (ANI: accept the message, ANO: send words)
     1B27     ANO only: end of message when the word count runs out
     B28-29   register select: 0 data, 1 word count/address, 2 vector
     B30-35   two PI channels (TOPS-20 sets both to the same channel)
   CONI, both sides: the same bits read back, plus
     1B4,1B5  interface powered and cabled
     1B18     IMP was down (latched)
     1B19     IMP is down (its ready line is off)
     1B23     done: input, the IMP sent the last bit; output, last bit sent
     1B24     word count overflow: this portion is done
     1B27     ANI: message request, the IMP has started a message
   DATAO with the word count/address register selected: count in B1-12
   (positive), address in B13-35, an executive virtual address (the
   driver gives section 5 addresses for its buffers on a KL10B).  The
   transfers go through the pager like the KL10's PI function word
   transfers.  DATAI reads the register back; after a message the address
   is the last location stored + 1.  DATAO with the vector register
   selected: the address of the interrupt instruction (an XPCW), executive
   virtual, and on ANI B10 = host ready line.

   Interrupts: ANI when (message request and not busy), word count
   overflow or done; ANO when word count overflow or done.  Any CONO
   clears the side's done and word count overflow flags.

   Network side: the same UDP framing as the H316 IMP's host interface
   (h316_hi.c / h316_udp.c), as kx10_imp.c uses: 16-bit words, word 0 a
   flag word (last packet of message, ready).

   The IMP program we run (IMP 3050, 1973) knows only the old 32-bit
   leader; TOPS-20 Release 4 uses only the 96-bit leader of 1977+.
   SET AN OLDIMP (the default) converts: host to IMP, a 96-bit leader is
   made into a 32-bit one and the host's padding (the count it set in its
   last NOP, 16-bit words) after the leader is dropped; IMP to host, the
   leader is made into a 96-bit one and that much padding is inserted
   before the text.  SET AN NEWIMP passes the bits as they are.
*/

#include "kx10_defs.h"

#ifndef NUM_DEVS_AN
#define NUM_DEVS_AN 0
#endif

#if NUM_DEVS_AN > 0
#define ANI_DEVNUM      0520
#define ANO_DEVNUM      0524

/* CONO/CONI bits */
#define AN_CLE          0400000         /* 1B18 clear errors (CONO) */
#define AN_IWD          0400000         /* 1B18 IMP was down (CONI) */
#define AN_RST          0200000         /* 1B19 reset (ANI CONO) */
#define AN_IID          0200000         /* 1B19 IMP is down (CONI) */
#define AN_DON          0010000         /* 1B23 done */
#define AN_WCO          0004000         /* 1B24 word count overflow */
#define AN_M36          0002000         /* 1B25 36 bit mode */
#define AN_BSY          0001000         /* 1B26 busy */
#define AN_MRQ          0000400         /* 1B27 ANI message request */
#define AN_END          0000400         /* 1B27 ANO end of message */
#define AN_SEL          0000300         /* B28-29 register select */
#define AN_SVAR         0000200
#define AN_SWAR         0000100
#define AN_PIA          0000077         /* B30-35 PI channels */
#define AN_PWR          030000000000LL  /* 1B4+1B5 powered, cable */
#define AN_HRL          0200000000LL    /* 1B10 host ready, in ANI vector */
#define AN_ADDR         037777777       /* B13-35 */
#define AN_WC(w)        ((int)(((w) >> 23) & 07777))

#define PFLG_FINAL      00001           /* UDP flag word */
#define PFLG_READY      00002
#define AN_MAXW         16384           /* 16-bit words in a message */
#define AN_MAXB         (AN_MAXW * 16)

#define UNIT_V_OLD      (UNIT_V_UF + 0)
#define UNIT_OLD        (1 << UNIT_V_OLD)

struct an_side {
    uint32      cono;           /* last CONO: mode, busy, end, select, PIA */
    uint32      flags;          /* DON, WCO */
    uint64      war;            /* word count and address */
    uint64      var;            /* vector (ANI: and host ready) */
};

static struct an_side ani, ano;
static int      imp_ready;      /* IMP's ready line, from its UDP packets */
static uint32   imp_heard;      /* sim_os_msec() of the last packet */
static int      imp_was_down;
static int      host_ready;
static int32    an_link = -1;
static int      an_pad;         /* padding count (16-bit words), last NOP */
/* input message */
static uint8    ibits[AN_MAXB / 8 + 64];
static int      ilen, ipos;     /* bits */
static int      ivalid;         /* a message is waiting */
static int      istarted;       /* the host has started reading it */
static uint16   rbuf[AN_MAXW + 2];
static int      rlen;           /* 16-bit words gathered so far */
/* output message */
static uint8    obits[AN_MAXB / 8 + 64];
static int      olen;

t_stat          an_devio(uint32 dev, uint64 *data);
t_addr          an_devirq(uint32 dev, t_addr addr);
t_stat          an_psrv(UNIT *uptr);
t_stat          an_isrv(UNIT *uptr);
t_stat          an_osrv(UNIT *uptr);
t_stat          an_reset(DEVICE *dptr);
t_stat          an_attach(UNIT *uptr, CONST char *cptr);
t_stat          an_detach(UNIT *uptr);
t_stat          an_help(FILE *st, DEVICE *dptr, UNIT *uptr, int32 flag, const char *cptr);
const char     *an_description(DEVICE *dptr);

extern int32 tmxr_poll;
extern t_stat udp_create (DEVICE *dptr, const char *premote, int32 *pln);
extern t_stat udp_release (DEVICE *dptr, int32 link);
extern t_stat udp_send (DEVICE *dptr, int32 link, uint16 *pdata, uint16 count);
extern int32 udp_receive (DEVICE *dptr, int32 link, uint16 *pdata, uint16 maxbuf);

UNIT an_unit[] = {
    {UDATA(an_psrv, UNIT_IDLE+UNIT_ATTABLE+UNIT_OLD, 0)},  /* polls the IMP */
    {UDATA(an_osrv, UNIT_IDLE+UNIT_DIS, 0)},               /* output */
    {UDATA(an_isrv, UNIT_IDLE+UNIT_DIS, 0)},               /* input */
};

DIB an_dib = {ANI_DEVNUM, 2, &an_devio, &an_devirq};

MTAB an_mod[] = {
    { UNIT_OLD, UNIT_OLD, "OLDIMP", "OLDIMP", NULL, NULL, NULL,
          "IMP knows only 32-bit leaders: convert (default)"},
    { UNIT_OLD, 0, "NEWIMP", "NEWIMP", NULL, NULL, NULL,
          "IMP takes 96-bit leaders: no conversion"},
    { 0 }
};

#define DEBUG_MSG       0x0100000
#define DEBUG_UDP       0x0000004       /* IMP_DBG_UDP of h316_udp.c */
DEBTAB an_debug[] = {
    {"CMD", DEBUG_CMD, "Show command execution to devices"},
    {"DATA", DEBUG_DATA, "Show data transfers"},
    {"DETAIL", DEBUG_DETAIL, "Show details about device"},
    {"EXP", DEBUG_EXP, "Show exception information"},
    {"CONI", DEBUG_CONI, "Show coni instructions"},
    {"CONO", DEBUG_CONO, "Show cono instructions"},
    {"DATAIO", DEBUG_DATAIO, "Show datai and datao instructions"},
    {"IRQ", DEBUG_IRQ, "Show IRQ requests"},
    {"MSG", DEBUG_MSG, "Show leaders of messages"},
    {"UDP", DEBUG_UDP, "Show UDP packets"},
    {0, 0}
};

REG an_reg[] = {
    {ORDATA(ICONO, ani.cono, 18), REG_RO},
    {ORDATA(OCONO, ano.cono, 18), REG_RO},
    {ORDATA(IWAR, ani.war, 36), REG_RO},
    {ORDATA(OWAR, ano.war, 36), REG_RO},
    {ORDATA(IVAR, ani.var, 36), REG_RO},
    {ORDATA(OVAR, ano.var, 36), REG_RO},
    {FLDATA(IMPRDY, imp_ready, 0), REG_RO},
    {FLDATA(HOSTRDY, host_ready, 0), REG_RO},
    {DRDATA(PAD, an_pad, 8), REG_RO},
    {0}
};

DEVICE an_dev = {
    "AN", an_unit, an_reg, an_mod,
    3, 8, 0, 1, 8, 36,
    NULL, NULL, &an_reset, NULL, &an_attach, &an_detach,
    &an_dib, DEV_DISABLE | DEV_DIS | DEV_DEBUG, 0, an_debug,
    NULL, NULL, &an_help, NULL, NULL, &an_description
};

/* Bit strings, most significant bit first */
static int getbit(uint8 *b, int n)
{
    return (b[n >> 3] >> (7 - (n & 7))) & 1;
}

static void putbit(uint8 *b, int n, int v)
{
    if (v)
        b[n >> 3] |= 0200 >> (n & 7);
    else
        b[n >> 3] &= ~(0200 >> (n & 7));
}

static uint32 getfield(uint8 *b, int len, int pos, int n)
{
    uint32 v = 0;
    while (n-- > 0) {
        v = (v << 1) | ((pos < len) ? getbit(b, pos) : 0);
        pos++;
    }
    return v;
}

static void putfield(uint8 *b, int pos, int n, uint32 v)
{
    int i;
    for (i = n - 1; i >= 0; i--)
        putbit(b, pos++, (v >> i) & 1);
}

static int an_pi(struct an_side *s)
{
    int lvl = s->cono & 07;
    if (lvl == 0)
        lvl = (s->cono >> 3) & 07;
    return lvl;
}

static void an_check_irq(void)
{
    int lvl;

    /* No interrupt without a vector: TOPS-20 loads the vectors when it
       brings the IMP up (IMPRSS), but sends a "host going down" message
       at a shutdown even if it never did; through the standard channel
       location that was a PI6ERR BUGCHK loop. */
    clr_interrupt(ANI_DEVNUM);
    lvl = (ani.var & AN_ADDR) ? an_pi(&ani) : 0;
    if (lvl && ((ani.flags & (AN_DON|AN_WCO)) ||
                (ivalid && !istarted && (ani.cono & AN_BSY) == 0))) {
        sim_debug(DEBUG_IRQ, &an_dev, "ANI irq %o flags %06o\n", lvl, ani.flags);
        set_interrupt(ANI_DEVNUM, lvl);
    }
    clr_interrupt(ANO_DEVNUM);
    lvl = (ano.var & AN_ADDR) ? an_pi(&ano) : 0;
    if (lvl && (ano.flags & (AN_DON|AN_WCO))) {
        sim_debug(DEBUG_IRQ, &an_dev, "ANO irq %o flags %06o\n", lvl, ano.flags);
        set_interrupt(ANO_DEVNUM, lvl);
    }
}

static uint64 an_coni(struct an_side *s, int input)
{
    uint64 v = (s->cono & (AN_M36|AN_BSY|AN_SEL|AN_PIA|(input ? 0 : AN_END))) |
               s->flags;
    if (input && ivalid && !istarted && (s->cono & AN_BSY) == 0)
        v |= AN_MRQ;
    if (an_unit[0].flags & UNIT_ATT)
        v |= AN_PWR;
    if (!(an_unit[0].flags & UNIT_ATT) || !imp_ready)
        v |= AN_IID;
    if (imp_was_down)
        v |= AN_IWD;
    return v;
}

static void an_send_ready(void)
{
    uint16 w = host_ready ? PFLG_READY : 0;
    if (an_link >= 0)
        (void)udp_send(&an_dev, an_link, &w, 1);
}

static void an_dump_leader(const char *what, uint8 *b, int len)
{
    if ((an_dev.dctrl & DEBUG_MSG) == 0)
        return;
    if (getfield(b, len, 4, 4) == 017)
        sim_debug(DEBUG_MSG, &an_dev,
           "%s %d bits: long leader type %o hty %03o host %o imp %o link %o sub %o\n",
           what, len, getfield(b, len, 24, 8), getfield(b, len, 32, 8),
           getfield(b, len, 40, 8), getfield(b, len, 48, 16),
           getfield(b, len, 64, 8), getfield(b, len, 76, 4));
    else
        sim_debug(DEBUG_MSG, &an_dev,
           "%s %d bits: leader %011o type %o host %o link %o\n", what, len,
           getfield(b, len, 0, 32), getfield(b, len, 4, 4),
           getfield(b, len, 8, 8), getfield(b, len, 16, 8));
}

/* Host to IMP: the message in obits is complete. */
static void an_send_message(void)
{
    static uint8  cb[AN_MAXB / 8 + 64];
    static uint16 data[AN_MAXW + 2];
    uint8  *b = obits;
    int     len = olen;
    int     i, n;

    an_dump_leader("H2I", obits, olen);
    if ((an_unit[0].flags & UNIT_OLD) && olen >= 96 &&
        getfield(obits, olen, 4, 4) == 017) {
        uint32 type = getfield(obits, olen, 24, 8);
        uint32 hty = getfield(obits, olen, 32, 8);
        uint32 host = getfield(obits, olen, 40, 8);
        uint32 imp = getfield(obits, olen, 48, 16);
        uint32 link = getfield(obits, olen, 64, 8);
        uint32 mid = getfield(obits, olen, 72, 4);
        uint32 sub = getfield(obits, olen, 76, 4);
        uint32 flg = getfield(obits, olen, 20, 4);
        uint32 old;
        int    skip = 96;

        if (type == 4) {                /* NOP: sets the padding */
            an_pad = sub;
            old = 4 << 24;
            len = 0;
        } else {
            if (type == 0 && sub == 3) {   /* uncontrolled */
                type = 3;
                sub = 0;
            }
            old = ((hty & 0200) ? 1u << 31 : 0) |
                  ((host >= 252) ? 1u << 30 : 0) |
                  (((flg >> 2) & 3) << 28) |
                  ((type & 017) << 24) |
                  ((host & 3) << 22) | ((imp & 077) << 16) |
                  ((link & 0377) << 8) | ((mid & 017) << 4) | (sub & 017);
            if (olen > 96)
                skip += 16 * an_pad;
            len = olen - skip;
            if (len < 0)
                len = 0;
        }
        memset(cb, 0, (32 + len + 7) / 8 + 2);
        putfield(cb, 0, 32, old);
        for (i = 0; i < len; i++)
            putbit(cb, 32 + i, getbit(obits, skip + i));
        b = cb;
        len += 32;
        /* A leader alone is 32 bits now; the IMP program takes a message
           that ends with its second word as one of "less than 32 bits"
           (error in leader, subtype 1).  TENEX sends 36 bits for these. */
        if (len < 48)
            len = 48;
        an_dump_leader("H2I old", cb, len);
    }
    n = (len + 15) / 16;
    data[0] = PFLG_FINAL | (host_ready ? PFLG_READY : 0);
    for (i = 0; i < n; i++)
        data[i + 1] = (uint16)getfield(b, len, i * 16, 16);
    if (an_dev.dctrl & DEBUG_MSG) {
        char line[100];
        int  k = 0;
        for (i = 0; i < n; i++) {
            k += sprintf(line + k, " %06o", data[i + 1]);
            if (k > 84 || i == n - 1) {
                sim_debug(DEBUG_MSG, &an_dev, "H2I words:%s\n", line);
                k = 0;
            }
        }
    }
    if (an_link >= 0)
        (void)udp_send(&an_dev, an_link, data, (uint16)(n + 1));
}

/* IMP to host: a complete message is in rbuf[0..rlen-1]. */
static void an_take_message(void)
{
    int len = rlen * 16;
    int i;

    if (an_dev.dctrl & DEBUG_MSG) {
        char line[100];
        int  k = 0;
        for (i = 0; i < rlen; i++) {
            k += sprintf(line + k, " %06o", rbuf[i]);
            if (k > 84 || i == rlen - 1) {
                sim_debug(DEBUG_MSG, &an_dev, "I2H words:%s\n", line);
                k = 0;
            }
        }
    }
    memset(ibits, 0, sizeof(ibits));
    if ((an_unit[0].flags & UNIT_OLD) && len >= 32) {
        static uint8 rb[AN_MAXB / 8 + 64];
        uint32 old, type, host, sub;
        int    pad, body;

        for (i = 0; i < rlen; i++) {
            rb[2 * i] = rbuf[i] >> 8;
            rb[2 * i + 1] = rbuf[i] & 0377;
        }
        an_dump_leader("I2H old", rb, len);
        old = getfield(rb, len, 0, 32);
        type = (old >> 24) & 017;
        sub = old & 017;
        host = (old >> 22) & 3;
        if (old & (1u << 30))
            host += 252;
        if (type == 3) {
            type = 0;
            sub = 3;
        }
        putfield(ibits, 4, 4, 017);                     /* format */
        putfield(ibits, 20, 4, ((old >> 28) & 3) << 2); /* flags */
        putfield(ibits, 24, 8, type);
        putfield(ibits, 32, 8, (old & (1u << 31)) ? 0200 : 0);
        putfield(ibits, 40, 8, host);
        putfield(ibits, 48, 16, (old >> 16) & 077);
        putfield(ibits, 64, 8, (old >> 8) & 0377);
        putfield(ibits, 72, 4, (old >> 4) & 017);
        putfield(ibits, 76, 4, sub);
        body = len - 32;
        pad = body > 0 ? 16 * an_pad : 0;
        for (i = 0; i < body; i++)
            putbit(ibits, 96 + pad + i, getbit(rb, 32 + i));
        ilen = 96 + pad + body;
    } else {
        for (i = 0; i < rlen; i++) {
            ibits[2 * i] = rbuf[i] >> 8;
            ibits[2 * i + 1] = rbuf[i] & 0377;
        }
        ilen = len;
    }
    an_dump_leader("I2H", ibits, ilen);
    ipos = 0;
    ivalid = 1;
    istarted = 0;
}

static void an_poll_udp(void)
{
    static uint16 data[AN_MAXW + 2];
    int32 count;

    if (an_link < 0)
        return;
    while (!ivalid) {
        count = udp_receive(&an_dev, an_link, data, AN_MAXW + 1);
        if (count <= 0) {
            /* The IMP repeats its ready state about once a simulated
               second when idle (net/h316-udp.patch); a minute of silence
               means it has stopped.  (5 seconds was too short on a busy
               host: TOPS-20 saw the IMP flap and recycled its NCP.) */
            if (imp_ready && sim_os_msec() - imp_heard > 60000) {
                imp_ready = 0;
                imp_was_down = 1;
            }
            return;
        }
        imp_heard = sim_os_msec();
        if (data[0] & PFLG_READY)
            imp_ready = 1;
        else {
            if (imp_ready)
                imp_was_down = 1;
            imp_ready = 0;
        }
        if (count > 1 && rlen + count - 1 <= AN_MAXW) {
            memcpy(&rbuf[rlen], &data[1], (count - 1) * sizeof(uint16));
            rlen += count - 1;
        }
        if ((data[0] & PFLG_FINAL) && rlen > 0) {
            if (host_ready)
                an_take_message();
            rlen = 0;
        }
    }
}

/* Move words from the input message into memory. */
static void an_input(void)
{
    uint64  w;
    t_addr  pa;
    int     wc = AN_WC(ani.war);
    t_addr  ad = (t_addr)(ani.war & AN_ADDR);
    int     nb = (ani.cono & AN_M36) ? 36 : 32;
    int     i;

    if ((ani.cono & AN_BSY) == 0 || !ivalid)
        return;
    while (wc > 0 && ipos < ilen) {
        w = 0;
        for (i = 0; i < nb; i++) {
            w = (w << 1) | ((ipos < ilen) ? getbit(ibits, ipos) : 0);
            ipos++;
        }
        if (nb == 32)
            w <<= 4;
        if (exec_page_lookup_sect(ad, 1, &pa) || pa >= MEMSIZE)
            sim_debug(DEBUG_EXP, &an_dev, "ANI no memory at %08o\n", ad);
        else
            M[pa] = w;
        sim_debug(DEBUG_DATA, &an_dev, "ANI %08o %012llo\n", ad, w);
        ad = (ad + 1) & AN_ADDR;
        wc--;
    }
    ani.war = ((uint64)wc << 23) | ad;
    ani.cono &= ~AN_BSY;
    if (ipos >= ilen) {
        ani.flags |= AN_DON;
        ivalid = 0;
        istarted = 0;
    } else
        ani.flags |= AN_WCO;
}

/* Move words from memory into the output message. */
static void an_output(void)
{
    uint64  w;
    t_addr  pa;
    int     wc = AN_WC(ano.war);
    t_addr  ad = (t_addr)(ano.war & AN_ADDR);
    int     nb = (ano.cono & AN_M36) ? 36 : 32;
    int     i;

    if ((ano.cono & AN_BSY) == 0)
        return;
    while (wc > 0) {
        w = 0;
        if (exec_page_lookup_sect(ad, 0, &pa) || pa >= MEMSIZE)
            sim_debug(DEBUG_EXP, &an_dev, "ANO no memory at %08o\n", ad);
        else
            w = M[pa];
        sim_debug(DEBUG_DATA, &an_dev, "ANO %08o %012llo\n", ad, w);
        for (i = 35; i >= 36 - nb; i--)
            if (olen < AN_MAXB)
                putbit(obits, olen++, (int)((w >> i) & 1));
        ad = (ad + 1) & AN_ADDR;
        wc--;
    }
    ano.war = ((uint64)wc << 23) | ad;
    ano.cono &= ~AN_BSY;
    if (ano.cono & AN_END) {
        an_send_message();
        olen = 0;
        memset(obits, 0, sizeof(obits));
        ano.flags |= AN_DON;
    } else
        ano.flags |= AN_WCO;
}

t_stat an_psrv(UNIT *uptr)
{
    an_poll_udp();
    if ((ani.cono & AN_BSY) && ivalid && !sim_is_active(&an_unit[2]))
        sim_activate(&an_unit[2], 50);
    an_check_irq();
    if (uptr->flags & UNIT_ATT)
        sim_clock_coschedule(uptr, tmxr_poll);
    return SCPE_OK;
}

t_stat an_isrv(UNIT *uptr)
{
    if ((ani.cono & AN_BSY) && ivalid) {
        istarted = 1;
        an_input();
    }
    an_check_irq();
    return SCPE_OK;
}

t_stat an_osrv(UNIT *uptr)
{
    an_output();
    an_check_irq();
    return SCPE_OK;
}

static void an_cono(struct an_side *s, uint64 data)
{
    s->cono = (uint32)(data & (AN_M36|AN_BSY|AN_END|AN_SEL|AN_PIA));
    s->flags &= ~(AN_DON|AN_WCO);
    if (data & AN_CLE)
        imp_was_down = 0;
}

t_stat an_devio(uint32 dev, uint64 *data)
{
    struct an_side *s = ((dev & 0774) == ANI_DEVNUM) ? &ani : &ano;
    int    input = (s == &ani);

    switch (dev & 03) {
    case CONO:
        sim_debug(DEBUG_CONO, &an_dev, "%s CONO %06o PC=%06o\n",
                  input ? "ANI" : "ANO", (uint32)(*data & RMASK), PC);
        if (input && (*data & AN_RST)) {
            /* The whole interface, but not the host ready line */
            ani.cono = ano.cono = 0;
            ani.flags = ano.flags = 0;
            ani.war = ano.war = 0;
            if (istarted)
                ivalid = 0;
            istarted = 0;
            olen = 0;
            memset(obits, 0, sizeof(obits));
            sim_cancel(&an_unit[1]);
            sim_cancel(&an_unit[2]);
        }
        an_cono(s, *data & ~(uint64)(input ? AN_RST : 0));
        if (input && (s->cono & AN_BSY) && ivalid)
            istarted = 1;
        if (s->cono & AN_BSY)
            sim_activate(&an_unit[input ? 2 : 1], 50);
        break;
    case CONI:
        *data = an_coni(s, input);
        sim_debug(DEBUG_CONI, &an_dev, "%s CONI %012llo PC=%06o\n",
                  input ? "ANI" : "ANO", *data, PC);
        break;
    case DATAO:
        sim_debug(DEBUG_DATAIO, &an_dev, "%s DATAO %012llo sel %o PC=%06o\n",
                  input ? "ANI" : "ANO", *data, (s->cono & AN_SEL) >> 6, PC);
        if ((s->cono & AN_SEL) == AN_SVAR) {
            s->var = *data;
            if (input) {
                int hr = (*data & AN_HRL) != 0;
                if (hr != host_ready) {
                    host_ready = hr;
                    an_send_ready();
                    if (!hr) {
                        ivalid = istarted = 0;
                        rlen = 0;
                    }
                }
            }
        } else
            s->war = *data;
        break;
    case DATAI:
        *data = ((s->cono & AN_SEL) == AN_SVAR) ? s->var : s->war;
        sim_debug(DEBUG_DATAIO, &an_dev, "%s DATAI %012llo PC=%06o\n",
                  input ? "ANI" : "ANO", *data, PC);
        break;
    }
    an_check_irq();
    return SCPE_OK;
}

/* The interrupt instruction is at the address in the vector register,
   an executive virtual address. */
t_addr an_devirq(uint32 dev, t_addr addr)
{
    struct an_side *s = ((dev & 0774) == ANI_DEVNUM) ? &ani : &ano;
    t_addr va = (t_addr)(s->var & AN_ADDR);
    t_addr pa;

    if (va == 0)
        return addr;
    if (exec_page_lookup_sect(va, 0, &pa)) {
        sim_debug(DEBUG_EXP, &an_dev, "%s vector %08o not mapped\n",
                  (s == &ani) ? "ANI" : "ANO", va);
        return addr;
    }
    sim_debug(DEBUG_IRQ, &an_dev, "%s vector %08o = %08o\n",
              (s == &ani) ? "ANI" : "ANO", va, pa);
    return pa | IRQ_PHYS;
}

t_stat an_reset(DEVICE *dptr)
{
    memset(&ani, 0, sizeof(ani));
    memset(&ano, 0, sizeof(ano));
    host_ready = 0;
    imp_was_down = 0;
    ivalid = istarted = 0;
    rlen = olen = 0;
    an_pad = 0;
    clr_interrupt(ANI_DEVNUM);
    clr_interrupt(ANO_DEVNUM);
    if (an_unit[0].flags & UNIT_ATT)
        sim_clock_coschedule(&an_unit[0], tmxr_poll);
    return SCPE_OK;
}

t_stat an_attach(UNIT *uptr, CONST char *cptr)
{
    t_stat r;

    if (cptr == NULL || *cptr == 0)
        return SCPE_ARG;
    if (uptr != &an_unit[0])
        return SCPE_NOATT;
    r = udp_create(&an_dev, cptr, &an_link);
    if (r != SCPE_OK)
        return r;
    uptr->filename = (char *)malloc(strlen(cptr) + 1);
    if (uptr->filename != NULL)
        strcpy(uptr->filename, cptr);
    uptr->flags |= UNIT_ATT;
    imp_ready = 0;
    rlen = 0;
    sim_activate(uptr, 1000);
    return SCPE_OK;
}

t_stat an_detach(UNIT *uptr)
{
    if ((uptr->flags & UNIT_ATT) == 0)
        return SCPE_OK;
    if (an_link >= 0)
        udp_release(&an_dev, an_link);
    an_link = -1;
    sim_cancel(uptr);
    sim_cancel(&an_unit[1]);
    sim_cancel(&an_unit[2]);
    free(uptr->filename);
    uptr->filename = NULL;
    uptr->flags &= ~UNIT_ATT;
    imp_ready = 0;
    return SCPE_OK;
}

t_stat an_help(FILE *st, DEVICE *dptr, UNIT *uptr, int32 flag, const char *cptr)
{
    fprintf(st, "AN20 IMP interface (TOPS-20AN), devices 520 and 524\n\n");
    fprintf(st, "    sim> SET AN ENABLE\n");
    fprintf(st, "    sim> ATTACH AN <local port>:<IMP host>:<IMP port>\n\n");
    fprintf(st, "Speaks the H316 IMP host interface's UDP framing.  SET AN OLDIMP\n");
    fprintf(st, "(default) converts between TOPS-20's 96-bit leaders and the 32-bit\n");
    fprintf(st, "leaders of an IMP program from before 1977; SET AN NEWIMP does not.\n");
    fprint_set_help(st, dptr);
    fprint_show_help(st, dptr);
    fprint_reg_help(st, dptr);
    return SCPE_OK;
}

const char *an_description(DEVICE *dptr)
{
    return "AN20 ARPANET IMP interface";
}
#endif
