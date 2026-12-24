/* A stand-in for libcamo_wallet, used by ffi_lock_test.dart: no wallet, only the call order. prepare and commit take
   400 ms; any call that reaches a wallet while it is closed, or a close during prepare/commit, is counted. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
static volatile int open_, busy, bad, commits, wiped, prepares;
static char seed_[64], buf[64];
static void *W = (void *)&open_;
static void use(void) { if (!open_) bad++; }
int fake_bad(void) { return bad; }
int fake_commits(void) { return commits; }
int fake_prepares(void) { return prepares; }
int fake_is_open(void) { return open_; }
int fake_wiped(void) { return wiped; }
int camo_wallet_exists(const char *p) { (void)p; return 1; }
const char *camo_last_error(void) { return "fake error"; }
void *camo_wallet_open(const char *p, const char *pw, int n) { (void)p; (void)pw; (void)n; if (open_) return 0; /* file still in use */ open_ = 1; return W; }
const char *camo_wallet_seed(void *w) { (void)w; use(); strcpy(seed_, "one two three"); wiped = 0; return seed_; }
void camo_wipe_strings(void) { memset(seed_, 0, sizeof seed_); wiped = 1; }
int camo_wallet_start_refresh(void *w) { (void)w; use(); return 1; }
uint64_t camo_wallet_height(void *w) { (void)w; use(); if (busy) bad++; return 10; }
uint64_t camo_wallet_daemon_height(void *w) { (void)w; use(); return 10; }
uint64_t camo_wallet_balance(void *w) { (void)w; use(); return 9000; }
uint64_t camo_wallet_unlocked_balance(void *w) { (void)w; use(); return 9000; }
int camo_wallet_store(void *w) { (void)w; use(); if (busy) bad++; return 1; }
int camo_wallet_history_refresh(void *w) { (void)w; use(); return 1; }
int camo_wallet_history_count(void *w) { (void)w; use(); return 0; }
uint32_t camo_wallet_num_subaddresses(void *w) { (void)w; use(); return 1; }
int camo_wallet_add_subaddress(void *w, const char *l) { (void)w; (void)l; use(); if (busy) bad++; return 1; }
const char *camo_wallet_address(void *w, uint32_t i) { (void)w; use(); sprintf(buf, "addr%u", i); return buf; }
int camo_address_valid(const char *a, int n) { (void)n; return a[0] == 'C'; }
static uint64_t amount_;
/* not one usleep(): Dart's profiler signals would end it early */
static long long now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000LL + t.tv_nsec / 1000000; }
static void wait_ms(int ms) { const long long end = now_ms() + ms; while (now_ms() < end) usleep(5000); }
/* a node that answers slowly: connecting and asking for its state take this long */
static volatile int slow_, waiting;
int fake_slow(void) { slow_ = 1500; return 0; }
int fake_fast(void) { slow_ = 0; return 0; }
static void node_wait(void) { use(); if (busy) bad++; waiting++; wait_ms(slow_); waiting--; use(); }
int camo_wallet_connect(void *w, const char *d, int t) { (void)w; (void)d; (void)t; node_wait(); return 1; }
int camo_wallet_connected(void *w) { (void)w; node_wait(); return 1; }
int camo_wallet_close(void *w, int s) { (void)w; (void)s; if (busy || waiting || !open_) bad++; wait_ms(slow_); open_ = 0; return 1; }
static void work(void) { use(); if (busy || waiting) bad++; busy = 1; wait_ms(400); busy = 0; use(); }
int camo_wallet_prepare(void *w, const char *a, uint64_t amt, int s, int p) { (void)w; (void)a; (void)s; (void)p; work(); amount_ = amt; prepares++; return 1; }
uint64_t camo_wallet_prepared_fee(void *w) { (void)w; use(); return 7; }
uint64_t camo_wallet_prepared_amount(void *w) { (void)w; use(); return amount_; }
const char *camo_wallet_commit(void *w) { (void)w; work(); commits++; return "txid"; }
