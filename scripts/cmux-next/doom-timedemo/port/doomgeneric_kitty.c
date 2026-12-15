// doomgeneric kitty-graphics terminal backend. GPL-2.0.
//
// Draws each frame with the kitty graphics protocol to stdout:
//   ESC _G a=T,f=24,s=W,v=H,i=1,p=1,q=2,C=1,m=1 ; <base64 4096> ESC \
//   ESC _G m=1 ; <base64 4096> ESC \  ...  ESC _G m=0 ; <last> ESC \
// The same image id (i=1) and placement id (p=1) are reused every frame, so
// the terminal replaces the image instead of accumulating new ones.
//
// Input: the tty is put in non-canonical no-echo mode and the kitty keyboard
// protocol is requested (CSI > 11 u: disambiguate + event types + all keys as
// escapes), which gives real key-release events in Ghostty/kitty. Legacy
// terminals still work: plain bytes and CSI arrows become a press followed by
// a release 120 ms later.
//
// Options: -kittycols N / -kittyrows N scale the placement to N cells.
//          -fps, -fpsfile PATH (see dg_bench.h).
#include "doomgeneric.h"
#include "doomkeys.h"
#include "dg_bench.h"
#include "m_argv.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

#define W DOOMGENERIC_RESX
#define H DOOMGENERIC_RESY
#define CHUNK 4096

static unsigned char rgb[W * H * 3];
static char b64[((W * H * 3 + 2) / 3) * 4 + 1];
static char *outbuf;
static size_t outcap;
static int tty_ok;
static struct termios saved_tio;
static int kitty_kbd;        // we asked for the kitty keyboard protocol
static int kitty_confirmed;  // the terminal answered CSI ? flags u
static char place_extra[64];
static int gfx_fd = 1;       // the terminal; doom's own printf goes elsewhere

// ---------------------------------------------------------------- output

static void write_all(int fd, const char *p, size_t n)
{
    while (n > 0)
    {
        ssize_t w = write(fd, p, n);
        if (w < 0)
        {
            if (errno == EINTR || errno == EAGAIN)
                continue;
            exit(2);
        }
        p += w;
        n -= (size_t)w;
    }
}

static void out_str(const char *s) { write_all(gfx_fd, s, strlen(s)); }

static size_t b64_encode(const unsigned char *in, size_t n, char *out)
{
    static const char tbl[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t i, o = 0;
    for (i = 0; i + 2 < n; i += 3)
    {
        uint32_t v = (in[i] << 16) | (in[i + 1] << 8) | in[i + 2];
        out[o++] = tbl[(v >> 18) & 63];
        out[o++] = tbl[(v >> 12) & 63];
        out[o++] = tbl[(v >> 6) & 63];
        out[o++] = tbl[v & 63];
    }
    if (i < n)
    {
        uint32_t v = in[i] << 16;
        if (i + 1 < n)
            v |= in[i + 1] << 8;
        out[o++] = tbl[(v >> 18) & 63];
        out[o++] = tbl[(v >> 12) & 63];
        out[o++] = (i + 1 < n) ? tbl[(v >> 6) & 63] : '=';
        out[o++] = '=';
    }
    out[o] = 0;
    return o;
}

// ---------------------------------------------------------------- tty

static void tty_restore(void)
{
    // close any APC cut by a signal first, so what follows is not payload
    out_str("\x1b\\");
    if (kitty_kbd)
        out_str("\x1b[<u");
    // delete our image, show cursor, leave alt screen
    out_str("\x1b_Ga=d,d=I,i=1,q=2\x1b\\\x1b[?25h\x1b[?1049l");
    if (tty_ok)
        tcsetattr(0, TCSAFLUSH, &saved_tio);
}

static void on_signal(int sig)
{
    tty_restore();
    signal(sig, SIG_DFL);
    raise(sig);
}

// ---------------------------------------------------------------- keys

#define KEYQ 64
static unsigned short keyq[KEYQ];
static unsigned kq_w, kq_r;

static void push_key(int pressed, unsigned char key)
{
    if (!key)
        return;
    keyq[kq_w] = (unsigned short)((pressed << 8) | key);
    kq_w = (kq_w + 1) % KEYQ;
}

// legacy-mode synthetic releases
static struct { unsigned char key; uint32_t at; } pending[16];

static void press_legacy(unsigned char key)
{
    int i, slot = -1;
    if (!key)
        return;
    uint32_t at = dgb_ticks_ms() + 120;
    for (i = 0; i < 16; i++)
        if (pending[i].key == key) { pending[i].at = at; return; }
    for (i = 0; i < 16; i++)
        if (!pending[i].key) { slot = i; break; }
    if (slot < 0)
        return;
    pending[slot].key = key;
    pending[slot].at = at;
    push_key(1, key);
}

static void flush_legacy(void)
{
    uint32_t now = dgb_ticks_ms();
    for (int i = 0; i < 16; i++)
        if (pending[i].key && (int32_t)(now - pending[i].at) >= 0)
        {
            push_key(0, pending[i].key);
            pending[i].key = 0;
        }
}

static unsigned char map_ascii(int c)
{
    switch (c)
    {
    case 13: case 10: return KEY_ENTER;
    case 27: return KEY_ESCAPE;
    case 9: return KEY_TAB;
    case 127: case 8: return KEY_BACKSPACE;
    case ' ': return KEY_USE;
    case '=': case '+': return KEY_EQUALS;
    case '-': return KEY_MINUS;
    }
    if (c >= 'A' && c <= 'Z')
        return (unsigned char)(c - 'A' + 'a');
    if (c >= 32 && c < 127)
        return (unsigned char)c;
    return 0;
}

// kitty functional key codes (CSI code u) and CSI ~ numbers
static unsigned char map_kitty_code(int code)
{
    switch (code)
    {
    case 57441: case 57447: return KEY_RSHIFT;        // shift
    case 57442: case 57448: return KEY_FIRE;          // ctrl
    case 57443: case 57449: return KEY_RALT;          // alt
    case 57399: return '0';
    }
    return map_ascii(code);
}

static unsigned char map_tilde(int n)
{
    switch (n)
    {
    case 2: return KEY_INS; case 3: return KEY_DEL;
    case 5: return KEY_PGUP; case 6: return KEY_PGDN;
    case 7: case 1: return KEY_HOME; case 8: case 4: return KEY_END;
    case 11: return KEY_F1; case 12: return KEY_F2; case 13: return KEY_F3;
    case 14: return KEY_F4; case 15: return KEY_F5; case 17: return KEY_F6;
    case 18: return KEY_F7; case 19: return KEY_F8; case 20: return KEY_F9;
    case 21: return KEY_F10; case 23: return KEY_F11; case 24: return KEY_F12;
    }
    return 0;
}

static unsigned char map_final(char f)
{
    switch (f)
    {
    case 'A': return KEY_UPARROW; case 'B': return KEY_DOWNARROW;
    case 'C': return KEY_RIGHTARROW; case 'D': return KEY_LEFTARROW;
    case 'H': return KEY_HOME; case 'F': return KEY_END;
    case 'P': return KEY_F1; case 'Q': return KEY_F2;
    case 'R': return KEY_F3; case 'S': return KEY_F4;
    }
    return 0;
}

static void emit(unsigned char key, int event, int legacy)
{
    if (legacy)
        press_legacy(key);
    else if (event == 3)
        push_key(0, key);
    else if (event == 1)
        push_key(1, key);
    // event 2 (repeat): doom tracks held state itself, ignore
}

// Parse one CSI sequence starting after "ESC [". Returns bytes consumed or 0
// if incomplete.
static size_t parse_csi(const unsigned char *p, size_t n)
{
    int params[4] = {0, 0, 0, 0};
    int sub[4] = {0, 0, 0, 0};   // second ':' field (event type for mods)
    int np = 0, in_sub = 0, priv = 0;
    size_t i;
    for (i = 0; i < n; i++)
    {
        unsigned char c = p[i];
        if (c >= '0' && c <= '9')
        {
            if (np < 4)
            {
                if (in_sub) sub[np] = sub[np] * 10 + (c - '0');
                else params[np] = params[np] * 10 + (c - '0');
            }
        }
        else if (c == ':') in_sub++;
        else if (c == ';') { np++; in_sub = 0; }
        else if (c == '?' || c == '>' || c == '<' || c == '=') priv = 1;
        else if (c >= 0x40 && c <= 0x7e)
        {
            int event = (np >= 1 && sub[1]) ? sub[1] : 1;
            int mods = np >= 1 ? params[1] : 0;
            int legacy = !kitty_confirmed;
            if (c == 'u' && priv)
            {
                kitty_confirmed = 1;   // reply to our CSI ? u query
                return i + 1;
            }
            if (c == 'u')
            {
                // ctrl-c quits (ISIG does not fire with the kitty protocol)
                if (params[0] == 'c' && mods && ((mods - 1) & 4))
                    exit(130);
                emit(map_kitty_code(params[0]), event, legacy);
            }
            else if (c == '~')
                emit(map_tilde(params[0]), event, legacy);
            else
                emit(map_final((char)c), event, legacy);
            return i + 1;
        }
    }
    return 0;
}

static unsigned char inbuf[512];
static size_t inlen;

static void poll_input(void)
{
    ssize_t r;
    if (!tty_ok)
        return;
    while ((r = read(0, inbuf + inlen, sizeof(inbuf) - inlen)) > 0)
        inlen += (size_t)r;
    size_t i = 0;
    while (i < inlen)
    {
        unsigned char c = inbuf[i];
        if (c == 0x1b)
        {
            if (i + 1 >= inlen)
            {
                // lone ESC at end of read: treat as Escape key
                press_legacy(KEY_ESCAPE);
                i++;
                continue;
            }
            if (inbuf[i + 1] == '[' || inbuf[i + 1] == 'O')
            {
                size_t used = parse_csi(inbuf + i + 2, inlen - i - 2);
                if (!used)
                    break;   // incomplete, wait for more bytes
                i += 2 + used;
                continue;
            }
            if (inbuf[i + 1] == '_')
            {
                // APC reply from the terminal (graphics ack): skip to ST
                size_t j = i + 2;
                while (j + 1 < inlen && !(inbuf[j] == 0x1b && inbuf[j + 1] == '\\'))
                    j++;
                if (j + 1 >= inlen)
                    break;
                i = j + 2;
                continue;
            }
            press_legacy(KEY_ESCAPE);
            i++;
            continue;
        }
        if (c == 3)
            exit(130);
        press_legacy(map_ascii(c));
        i++;
    }
    memmove(inbuf, inbuf + i, inlen - i);
    inlen -= i;
    if (inlen == sizeof(inbuf))
        inlen = 0;
}

// ---------------------------------------------------------------- DG_*

void DG_Init(void)
{
    int p;
    dgb_init("kitty");
    // Keep doom's console printf out of the picture: the terminal gets only
    // graphics on gfx_fd; fd 1 becomes stderr (or /dev/null if stderr is the
    // same terminal).
    gfx_fd = dup(1);
    if (isatty(2))
    {
        int dn = open("/dev/null", O_WRONLY);
        dup2(dn, 1);
        close(dn);
    }
    else
        dup2(2, 1);
    outcap = sizeof(b64) + (sizeof(b64) / CHUNK + 2) * 64 + 256;
    outbuf = malloc(outcap);

    if (isatty(0) && tcgetattr(0, &saved_tio) == 0)
    {
        struct termios t = saved_tio;
        t.c_lflag &= ~(ICANON | ECHO);
        t.c_iflag &= ~(IXON | ICRNL);
        t.c_cc[VMIN] = 0;
        t.c_cc[VTIME] = 0;
        tcsetattr(0, TCSAFLUSH, &t);
        fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
        tty_ok = 1;
    }
    kitty_kbd = tty_ok && !M_CheckParm("-nokittykbd");
    atexit(tty_restore);
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGHUP, on_signal);

    place_extra[0] = 0;
    p = M_CheckParmWithArgs("-kittycols", 1);
    if (p > 0)
        snprintf(place_extra, sizeof(place_extra), ",c=%d", atoi(myargv[p + 1]));
    p = M_CheckParmWithArgs("-kittyrows", 1);
    if (p > 0)
        snprintf(place_extra + strlen(place_extra),
                 sizeof(place_extra) - strlen(place_extra), ",r=%d",
                 atoi(myargv[p + 1]));

    // alt screen, hide cursor, clear; push kitty keyboard flags 1|2|8
    out_str("\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H");
    if (kitty_kbd)
        out_str("\x1b[>11u\x1b[?u");
}

void DG_DrawFrame(void)
{
    const uint32_t *src = (const uint32_t *)DG_ScreenBuffer;
    unsigned char *d = rgb;
    for (int i = 0; i < W * H; i++)
    {
        uint32_t v = src[i];          // 0x00RRGGBB
        *d++ = (unsigned char)(v >> 16);
        *d++ = (unsigned char)(v >> 8);
        *d++ = (unsigned char)v;
    }
    size_t n = b64_encode(rgb, sizeof(rgb), b64);

    size_t o = 0;
    o += (size_t)snprintf(outbuf + o, outcap - o, "\x1b[H");
    for (size_t off = 0; off < n; off += CHUNK)
    {
        size_t len = n - off < CHUNK ? n - off : CHUNK;
        int more = off + len < n;
        if (off == 0)
            o += (size_t)snprintf(outbuf + o, outcap - o,
                                  "\x1b_Ga=T,f=24,s=%d,v=%d,i=1,p=1,q=2,C=1%s,m=%d;",
                                  W, H, place_extra, more);
        else
            o += (size_t)snprintf(outbuf + o, outcap - o, "\x1b_Gm=%d;", more);
        memcpy(outbuf + o, b64 + off, len);
        o += len;
        outbuf[o++] = 0x1b;
        outbuf[o++] = '\\';
    }
    write_all(gfx_fd, outbuf, o);
    dgb_frame();
    poll_input();
    flush_legacy();
}

void DG_SleepMs(uint32_t ms)
{
    dgb_sleep_ms(ms);
    poll_input();
    flush_legacy();
}

uint32_t DG_GetTicksMs(void) { return dgb_ticks_ms(); }

int DG_GetKey(int *pressed, unsigned char *key)
{
    if (kq_r == kq_w)
        return 0;
    unsigned short k = keyq[kq_r];
    kq_r = (kq_r + 1) % KEYQ;
    *pressed = k >> 8;
    *key = k & 0xff;
    return 1;
}

void DG_SetWindowTitle(const char *title)
{
    // OSC 2 sets the terminal tab title
    char buf[256];
    snprintf(buf, sizeof(buf), "\x1b]2;%s\x07", title);
    out_str(buf);
}

int main(int argc, char **argv)
{
    doomgeneric_Create(argc, argv);
    for (;;)
        doomgeneric_Tick();
    return 0;
}
