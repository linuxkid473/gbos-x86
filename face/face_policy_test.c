// SPDX-License-Identifier: Apache-2.0
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include "gbos_face_policy.h"

int main(void)
{
	/* 1. IR liveness */
	assert(face_ir_liveness_ok(84.6f, 44.7f));
	assert(!face_ir_liveness_ok(50.0f, 45.0f));
	assert(!face_ir_liveness_ok(15.0f, 0.0f));

	/* 2. Cosine similarity */
	float a[FACE_FEAT_DIM] = {0}, b[FACE_FEAT_DIM] = {0};
	a[0] = 1.0f; a[1] = 2.0f;
	b[0] = 2.0f; b[1] = 4.0f;
	face_vec_l2_normalize(a, FACE_FEAT_DIM);
	face_vec_l2_normalize(b, FACE_FEAT_DIM);
	assert(face_cosine_sim(a, b, FACE_FEAT_DIM) > 0.999f);
	float c[FACE_FEAT_DIM] = {0}; c[5] = 1.0f;
	assert(face_cosine_sim(a, c, FACE_FEAT_DIM) < 0.001f);
	assert(FACE_FEAT_DIM == 128);
	assert(FACE_MAX_SUBTEMPLATES == 4);
	assert(FACE_STATE_MAGIC == 0x47424633U);

	/* 2b. Multi-subtemplate best cosine */
	struct face_user_state mst = {0};
	mst.n_feats = 2;
	for (int i = 0; i < FACE_FEAT_DIM; i++) {
		mst.feats[0][i] = c[i];
		mst.feats[1][i] = a[i];
	}
	assert(face_best_cosine(&mst, b) > 0.999f);
	assert(face_best_cosine(&mst, c) > 0.999f);
	mst.n_feats = 0;
	assert(face_best_cosine(&mst, b) == 0.0f);

	/* 3. Lockout state machine */
	struct face_user_state st = {0};
	int64_t until = 0;
	for (int i = 1; i < 5; i++)
		assert(face_record_failure(&st, 1000, &until) == 0);
	assert(face_record_failure(&st, 1000, &until) == 1);
	assert(until == 1000 + FACE_LOCKOUT_TIMED_MS);
	for (int i = 6; i < 20; i++)
		face_record_failure(&st, 2000, &until);
	assert(face_record_failure(&st, 2000, &until) == 2);
	assert(st.permanent);
	face_record_success(&st, &until);
	assert(!st.permanent && st.failed == 0 && until == 0);

	/* 4. Challenge TTL */
	struct face_challenge ch[1] = {{ .user = 10, .value = 42, .issued_ms = 1000 }};
	assert(face_challenge_valid(ch, 1, 10, 42, 5000));
	assert(!face_challenge_valid(ch, 1, 0, 42, 5000));
	assert(!face_challenge_valid(ch, 1, 10, 42, 1000 + FACE_CHALLENGE_TTL_MS + 1));

	printf("face_policy_test: all checks passed\n");
	return 0;
}
