// fipsvnc: FIPS VNC's mesh half. One in-process FIPS node (no system VPN)
// and a userspace TCP stack. C ABI; one mesh per process.
// Every char* returned or written to an out slot is the caller's: free it
// with fipsvnc_free_string.
#ifndef FIPSVNC_H
#define FIPSVNC_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Start as nsec with config_yaml (NULL/"": the starter, peered to the
// btcforplebs droplet). Blocks up to ~30 s: call off the main thread.
// 0 ok, -1 bad input, -2 already running, -4 would not start (*error_out).
int32_t fipsvnc_start(const char *nsec, const char *config_yaml, char **error_out);
// A loopback port (127.0.0.1) spliced to [npub]:port over the mesh, or <0.
// npub may be "npub1…" or "npub1….fips". The port takes ONE connection,
// within 10 s, then closes: dial it once, right away.
int32_t fipsvnc_forward(const char *npub, uint16_t port, char **error_out);
// Close a forward by its loopback port, with its connection. No-op if gone.
void fipsvnc_unforward(uint16_t local);
// {"running":true,"npub":…,"address":…,"peers":N,"opened":…,"open":…,
//  "rx":…,"tx":…,"last":"connected […]:5900"} or {"running":false}.
// Asks the node for its peers: may take up to 2 s, call off the main thread.
char *fipsvnc_status_json(void);
void fipsvnc_stop(void);
char *fipsvnc_generate_nsec(void);
char *fipsvnc_npub(const char *nsec);
// The npub's mesh address ("fd…"), a pure function of the key: the address
// to dial through the FIPS Node tunnel. NULL on a bad npub. Needs no mesh.
char *fipsvnc_address(const char *npub);
void fipsvnc_free_string(char *s);
#ifdef __cplusplus
}
#endif
#endif
