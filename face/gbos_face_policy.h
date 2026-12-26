// SPDX-License-Identifier: Apache-2.0
/*
 * Pure C policy, state, liveness, and matcher helpers for gbos_face.
 * Tested standalone on the host by face_policy_test.c.
 */
#ifndef GBOS_FACE_POLICY_H
#define GBOS_FACE_POLICY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#if __STDC_HOSTED__
#include <string.h>
#endif

#define FACE_MAX_ENROLL 1
#define FACE_FEAT_DIM 128
#define FACE_MAX_SUBTEMPLATES 4
#define FACE_STATE_MAGIC 0x47424633U
#define FACE_MAX_CHALLENGES 8
#define FACE_CHALLENGE_TTL_MS (10 * 60 * 1000LL)
#define FACE_HAT_MAX_AGE_MS (10 * 60 * 1000LL)
#define FACE_LOCKOUT_TIMED_FAILS 5
#define FACE_LOCKOUT_TIMED_MS 30000LL
#define FACE_LOCKOUT_PERM_FAILS 20
#define FACE_HAT_PASSWORD 1
#define FACE_LIVENESS_MIN_DELTA 12.0f
#define FACE_MATCH_MIN_COSINE 0.40f

/* Must match gatekeeper/soft_gk.c and fingerprint/gbos_fp.c */
static const uint8_t face_auth_key[32] = "gbos soft gatekeeper authtoken ";

struct face_hat {
	int64_t challenge, user_id, authenticator_id, timestamp_ms;
	int32_t type, mac_len;
	uint8_t mac[32];
};

struct face_user_state {
	uint32_t magic;
	int32_t user;
	int32_t n;
	int32_t id;
	int32_t failed;
	bool permanent;
	bool feat_require_attention;
	bool feat_require_diverse_poses;
	int32_t n_feats;
	float feats[FACE_MAX_SUBTEMPLATES][FACE_FEAT_DIM];
};

struct face_challenge {
	int32_t user;
	int64_t value;
	int64_t issued_ms;
};

struct face_lockout_clock {
	int32_t user;
	int64_t until_ms;
};

static inline void face_be64(uint8_t *p, uint64_t v)
{
	for (int i = 7; i >= 0; i--) {
		p[i] = (uint8_t)(v & 0xff);
		v >>= 8;
	}
}

static inline void face_be32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24);
	p[1] = (uint8_t)(v >> 16);
	p[2] = (uint8_t)(v >> 8);
	p[3] = (uint8_t)v;
}

static inline void face_hat_message(const struct face_hat *h, uint8_t out[37])
{
	out[0] = 0;
	memcpy(out + 1, &h->challenge, 8);
	memcpy(out + 9, &h->user_id, 8);
	memcpy(out + 17, &h->authenticator_id, 8);
	face_be32(out + 25, (uint32_t)h->type);
	face_be64(out + 29, (uint64_t)h->timestamp_ms);
}

static inline bool face_ct_eq(const uint8_t *a, const uint8_t *b, size_t n)
{
	uint8_t d = 0;
	for (size_t i = 0; i < n; i++)
		d |= a[i] ^ b[i];
	return d == 0;
}

static inline bool face_challenge_valid(const struct face_challenge *list, int count,
					int32_t user, int64_t val, int64_t now_ms)
{
	if (!val)
		return false;
	for (int i = 0; i < count; i++) {
		if (list[i].user == user && list[i].value == val &&
		    now_ms >= list[i].issued_ms &&
		    now_ms - list[i].issued_ms <= FACE_CHALLENGE_TTL_MS)
			return true;
	}
	return false;
}

static inline bool face_ir_liveness_ok(float mean_on_8bit, float mean_off_8bit)
{
	return (mean_on_8bit - mean_off_8bit) >= FACE_LIVENESS_MIN_DELTA &&
	       mean_on_8bit >= 20.0f;
}

static inline void face_vec_l2_normalize(float *v, int dim)
{
	float sum = 0.0f;
	for (int i = 0; i < dim; i++)
		sum += v[i] * v[i];
	if (sum <= 1e-9f)
		return;
	/* Newton-Raphson inv sqrt (avoids requiring libm in host-free contexts) */
	float x = sum;
	float r = 1.0f;
	if (x > 0.0f) {
		union { float f; uint32_t u; } u = { x };
		u.u = 0x5f3759dfU - (u.u >> 1);
		r = u.f;
		r = r * (1.5f - 0.5f * x * r * r);
		r = r * (1.5f - 0.5f * x * r * r);
		r = r * (1.5f - 0.5f * x * r * r);
	}
	for (int i = 0; i < dim; i++)
		v[i] *= r;
}

static inline float face_cosine_sim(const float *a, const float *b, int dim)
{
	float dot = 0.0f, na = 0.0f, nb = 0.0f;
	for (int i = 0; i < dim; i++) {
		dot += a[i] * b[i];
		na += a[i] * a[i];
		nb += b[i] * b[i];
	}
	if (na <= 1e-9f || nb <= 1e-9f)
		return 0.0f;
	float prod = na * nb;
	union { float f; uint32_t u; } u = { prod };
	u.u = 0x5f3759dfU - (u.u >> 1);
	float r = u.f;
	r = r * (1.5f - 0.5f * prod * r * r);
	r = r * (1.5f - 0.5f * prod * r * r);
	r = r * (1.5f - 0.5f * prod * r * r);
	return dot * r;
}


static inline float face_best_cosine(const struct face_user_state *st, const float *probe)
{
	int n = st->n_feats;
	if (n <= 0)
		return 0.0f;
	if (n > FACE_MAX_SUBTEMPLATES)
		n = FACE_MAX_SUBTEMPLATES;
	float best = -1.0f;
	for (int i = 0; i < n; i++) {
		float sim = face_cosine_sim(st->feats[i], probe, FACE_FEAT_DIM);
		if (sim > best)
			best = sim;
	}
	return best;
}

/* Returns: 0 = no lockout, 1 = timed lockout started, 2 = permanent lockout */
static inline int face_record_failure(struct face_user_state *st, int64_t now_ms,
				      int64_t *timed_until_ms)
{
	st->failed++;
	if (st->failed >= FACE_LOCKOUT_PERM_FAILS) {
		st->permanent = true;
		if (timed_until_ms) *timed_until_ms = 0;
		return 2;
	}
	if (st->failed > 0 && (st->failed % FACE_LOCKOUT_TIMED_FAILS) == 0) {
		if (timed_until_ms) *timed_until_ms = now_ms + FACE_LOCKOUT_TIMED_MS;
		return 1;
	}
	return 0;
}

static inline void face_record_success(struct face_user_state *st, int64_t *timed_until_ms)
{
	st->failed = 0;
	st->permanent = false;
	if (timed_until_ms) *timed_until_ms = 0;
}

#endif
