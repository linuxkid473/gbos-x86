// SPDX-License-Identifier: Apache-2.0
/*
 * gbos_face: android.hardware.biometrics.face.IFace/default (AIDL V5) for
 * Surface Pro 9's ST VD55G0 (SMO55F0) IR camera via Intel IPU6 ISYS.
 *
 * Security model:
 *  - Declared SensorStrength::WEAK (Class 2): unlocks lock screen and BIOMETRIC_WEAK
 *    prompts; never releases hardware auth-bound Keystore keys.
 *  - authenticate returns an empty HardwareAuthToken and getAuthenticatorId returns 0.
 *  - Only system_server (uid 1000) may call in.
 *  - Enrolling and resetLockout verify a fresh soft_gk password HardwareAuthToken.
 *  - Lockout: 30s after 5 consecutive rejects, permanent after 20 (persisted).
 *  - Milestone 2A uses an IR strobe bright/dark delta liveness gate plus a pluggable
 *    64-D spatial descriptor matcher (Milestone 2B drops in YuNet + SFace embeddings).
 *
 * Built freestanding against the image's own bionic / libbinder_ndk / libcrypto / liblog.
 * Exact V5 interface hash verified from lapis framework.jar:
 *   e6029311951274040efcf19821646c9166f30810
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

/* ---- bionic ---- */
typedef struct { void (**preinit_array)(void); void (**init_array)(void); void (**fini_array)(void);
		 size_t preinit_array_count, init_array_count, fini_array_count; } structors_array_t;
void __libc_init(void *raw_args, void (*onexit)(void), int (*main)(int, char **, char **),
		 const structors_array_t *structors) __attribute__((noreturn));
void *malloc(size_t); void *calloc(size_t, size_t); void free(void *);
void *memcpy(void *, const void *, size_t); void *memmove(void *, const void *, size_t); void *memset(void *, int, size_t);
int memcmp(const void *, const void *, size_t); size_t strlen(const char *);
int strcmp(const char *, const char *); int strncmp(const char *, const char *, size_t);
char *strstr(const char *, const char *); char *strchr(const char *, int);
int snprintf(char *, size_t, const char *, ...) __attribute__((format(printf, 3, 4)));
int vsnprintf(char *, size_t, const char *, va_list) __attribute__((format(printf, 3, 0)));
int getpid(void); int gettid(void);
void arc4random_buf(void *, size_t);
struct timespec { long tv_sec, tv_nsec; };
int clock_gettime(int, struct timespec *);
#define CLOCK_BOOTTIME 7
int open(const char *, int, ...); int close(int);
long read(int, void *, size_t); long write(int, const void *, size_t);
int ioctl(int, unsigned long, ...); int fsync(int); int rename(const char *, const char *);
int mkdir(const char *, unsigned int); int usleep(unsigned int);
void *mmap(void *, size_t, int, int, int, long);
int munmap(void *, size_t);
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_SHARED 1
#define MAP_FAILED ((void *)-1)
int *__errno(void);
#define errno (*__errno())
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 0100
#define O_TRUNC 01000
#define O_APPEND 02000
#define EINTR 4
#define ECANCELED 125

typedef struct { char __private[40]; } pthread_mutex_t;
typedef struct { char __private[48]; } pthread_cond_t;
typedef long pthread_t;
#define PTHREAD_MUTEX_INITIALIZER {{0}}
#define PTHREAD_COND_INITIALIZER {{0}}
int pthread_create(pthread_t *, const void *, void *(*)(void *), void *);
int pthread_mutex_lock(pthread_mutex_t *); int pthread_mutex_unlock(pthread_mutex_t *);
int pthread_cond_wait(pthread_cond_t *, pthread_mutex_t *);
int pthread_cond_signal(pthread_cond_t *);

/* ---- liblog ---- */
int __android_log_print(int prio, const char *tag, const char *fmt, ...);
#define LOG_TAG "gbos_face"
static int log_fd = -1;
static pthread_mutex_t log_mu = PTHREAD_MUTEX_INITIALIZER;

static void face_log_msg(int prio, const char *level, const char *fmt, ...)
{
	char msg[512], line[640];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(msg, sizeof(msg), fmt, ap);
	va_end(ap);
	__android_log_print(prio, LOG_TAG, "%s", msg);
	if (log_fd >= 0) {
		struct timespec ts = {0, 0};
		clock_gettime(CLOCK_BOOTTIME, &ts);
		int n = snprintf(line, sizeof(line), "[%5ld.%03ld] %s %s\n",
				 ts.tv_sec, ts.tv_nsec / 1000000L, level, msg);
		if (n > 0) {
			pthread_mutex_lock(&log_mu);
			(void)write(log_fd, line, (size_t)(n < (int)sizeof(line) ? n : (int)sizeof(line) - 1));
			pthread_mutex_unlock(&log_mu);
		}
	}
}
#define LOGI(...) face_log_msg(4, "I", __VA_ARGS__)
#define LOGW(...) face_log_msg(5, "W", __VA_ARGS__)
#define LOGE(...) face_log_msg(6, "E", __VA_ARGS__)

/* ---- libcrypto (HMAC-SHA256 for soft_gk HAT verification) ---- */
const void *EVP_sha256(void);
uint8_t *HMAC(const void *evp_md, const void *key, int key_len,
	      const uint8_t *d, size_t n, uint8_t *md, unsigned int *md_len);

/* ---- libbinder_ndk ---- */
typedef struct AIBinder AIBinder; typedef struct AIBinder_Class AIBinder_Class;
typedef struct AParcel AParcel; typedef struct AStatus AStatus;
typedef int32_t binder_status_t; typedef uint32_t transaction_code_t; typedef uint32_t binder_flags_t;
AIBinder_Class *AIBinder_Class_define(const char *descriptor, void *(*on_create)(void *),
	void (*on_destroy)(void *),
	binder_status_t (*on_transact)(AIBinder *, transaction_code_t, const AParcel *, AParcel *));
AIBinder *AIBinder_new(const AIBinder_Class *, void *args);
void *AIBinder_getUserData(AIBinder *);
bool AIBinder_associateClass(AIBinder *, const AIBinder_Class *);
void AIBinder_incStrong(AIBinder *); void AIBinder_decStrong(AIBinder *);
void AIBinder_markVintfStability(AIBinder *);
uint32_t AIBinder_getCallingUid(void);
binder_status_t AIBinder_prepareTransaction(AIBinder *, AParcel **in);
binder_status_t AIBinder_transact(AIBinder *, transaction_code_t, AParcel **in, AParcel **out, binder_flags_t);
void AParcel_delete(AParcel *);
int32_t AServiceManager_addService(AIBinder *, const char *instance);
bool ABinderProcess_setThreadPoolMaxThreadCount(uint32_t);
void ABinderProcess_joinThreadPool(void);
binder_status_t AParcel_readInt32(const AParcel *, int32_t *);
binder_status_t AParcel_readInt64(const AParcel *, int64_t *);
binder_status_t AParcel_readByte(const AParcel *, int8_t *);
binder_status_t AParcel_readBool(const AParcel *, bool *);
binder_status_t AParcel_readStrongBinder(const AParcel *, AIBinder **);
binder_status_t AParcel_readByteArray(const AParcel *, void *data,
	bool (*alloc)(void *data, int32_t len, int8_t **out));
binder_status_t AParcel_readInt32Array(const AParcel *, void *data,
	bool (*alloc)(void *data, int32_t len, int32_t **out));
binder_status_t AParcel_writeInt32(AParcel *, int32_t);
binder_status_t AParcel_writeInt64(AParcel *, int64_t);
binder_status_t AParcel_writeByte(AParcel *, int8_t);
binder_status_t AParcel_writeBool(AParcel *, bool);
binder_status_t AParcel_writeFloat(AParcel *, float);
binder_status_t AParcel_writeByteArray(AParcel *, const int8_t *, int32_t len);
binder_status_t AParcel_writeInt32Array(AParcel *, const int32_t *, int32_t len);
binder_status_t AParcel_writeString(AParcel *, const char *, int32_t len);
binder_status_t AParcel_writeStrongBinder(AParcel *, AIBinder *);
int32_t AParcel_getDataPosition(const AParcel *);
binder_status_t AParcel_setDataPosition(const AParcel *, int32_t);
binder_status_t AParcel_writeStatusHeader(AParcel *, const AStatus *);
AStatus *AStatus_newOk(void); void AStatus_delete(AStatus *);

#define STATUS_OK 0
#define STATUS_BAD_VALUE (-22)
#define STATUS_PERMISSION_DENIED (-1)
#define STATUS_UNKNOWN_TRANSACTION (-74)

#include "gbos_face_policy.h"

/* ---- AIDL V5 (verified against lapis framework.jar) ---- */
#define FACE_DESCRIPTOR "android.hardware.biometrics.face.IFace"
#define FACE_INSTANCE FACE_DESCRIPTOR "/default"
#define SESSION_DESCRIPTOR "android.hardware.biometrics.face.ISession"
#define CALLBACK_DESCRIPTOR "android.hardware.biometrics.face.ISessionCallback"
#define CANCEL_DESCRIPTOR "android.hardware.biometrics.common.ICancellationSignal"
#define FACE_VERSION 5
#define FACE_HASH "e6029311951274040efcf19821646c9166f30810"

enum {
	CB_CHALLENGE_GENERATED = 1,
	CB_CHALLENGE_REVOKED = 2,
	CB_AUTH_FRAME = 3,
	CB_ENROLL_FRAME = 4,
	CB_ERROR = 5,
	CB_ENROLL_PROGRESS = 6,
	CB_AUTH_SUCCEEDED = 7,
	CB_AUTH_FAILED = 8,
	CB_LOCKOUT_TIMED = 9,
	CB_LOCKOUT_PERMANENT = 10,
	CB_LOCKOUT_CLEARED = 11,
	CB_INTERACTION_DETECTED = 12,
	CB_ENROLLMENTS_ENUMERATED = 13,
	CB_FEATURES_RETRIEVED = 14,
	CB_FEATURE_SET = 15,
	CB_ENROLLMENTS_REMOVED = 16,
	CB_AUTHID_RETRIEVED = 17,
	CB_AUTHID_INVALIDATED = 18,
	CB_SESSION_CLOSED = 19,
};

enum {
	ERR_HW_UNAVAILABLE = 1,
	ERR_UNABLE_TO_PROCESS = 2,
	ERR_NO_SPACE = 4,
	ERR_CANCELED = 5,
	ERR_UNABLE_TO_REMOVE = 6,
};

enum {
	ACQ_GOOD = 1,
	ACQ_INSUFFICIENT = 2,
	ACQ_TOO_DARK = 4,
	ACQ_POOR_GAZE = 11,
	ACQ_NOT_DETECTED = 12,
};

#define SENSOR_ID 1
#define STRENGTH_WEAK 1
#define SENSOR_TYPE_IR 2
#define AID_SYSTEM 1000
#define DATA_DIR "/data/vendor/gbos_face"

static int64_t now_ms(void)
{
	struct timespec ts = {0, 0};
	clock_gettime(CLOCK_BOOTTIME, &ts);
	return (int64_t)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

#include "ir_capture.h"

static void write_ok_header(AParcel *p)
{
	AStatus *s = AStatus_newOk();
	AParcel_writeStatusHeader(p, s);
	AStatus_delete(s);
}

static int32_t begin_parcelable(AParcel *p)
{
	int32_t pos = AParcel_getDataPosition(p);
	AParcel_writeInt32(p, 0);
	return pos;
}

static void end_parcelable(AParcel *p, int32_t start)
{
	int32_t end = AParcel_getDataPosition(p);
	AParcel_setDataPosition(p, start);
	AParcel_writeInt32(p, end - start);
	AParcel_setDataPosition(p, end);
}

/* ---- State persistence ---- */
static void st_path(int32_t user, char *out, size_t len)
{
	snprintf(out, len, DATA_DIR "/u%d", user);
}

static void st_load(struct face_user_state *st, int32_t user)
{
	memset(st, 0, sizeof(*st));
	st->magic = FACE_STATE_MAGIC;
	st->user = user;
	st->feat_require_attention = false;
	st->feat_require_diverse_poses = false;
	char p[128];
	st_path(user, p, sizeof(p));
	int fd = open(p, O_RDONLY);
	if (fd < 0)
		return;
	struct face_user_state tmp;
	long r = read(fd, &tmp, sizeof(tmp));
	close(fd);
	if (r == (long)sizeof(tmp) && tmp.magic == FACE_STATE_MAGIC && tmp.user == user && tmp.n >= 0 && tmp.n <= FACE_MAX_ENROLL && tmp.n_feats >= 0 && tmp.n_feats <= FACE_MAX_SUBTEMPLATES)
		*st = tmp;
}

static void st_save(struct face_user_state *st)
{
	st->magic = FACE_STATE_MAGIC;
	mkdir(DATA_DIR, 0770);
	char p[128], tmp[140];
	st_path(st->user, p, sizeof(p));
	snprintf(tmp, sizeof(tmp), "%s.tmp", p);
	int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	if (fd < 0) {
		LOGE("st_save open(%s) failed: %d", tmp, errno);
		return;
	}
	(void)write(fd, st, sizeof(*st));
	fsync(fd);
	close(fd);
	rename(tmp, p);
}

/* ---- HardwareAuthToken read/write ---- */
struct byte_buf { int8_t *ptr; int32_t len; };
static bool alloc_bytes(void *data, int32_t len, int8_t **out)
{
	struct byte_buf *bb = (struct byte_buf *)data;
	if (len < 0 || len > 1024)
		return false;
	bb->len = len;
	if (len == 0) { bb->ptr = NULL; *out = NULL; return true; }
	bb->ptr = (int8_t *)malloc((size_t)len);
	if (!bb->ptr) return false;
	*out = bb->ptr;
	return true;
}

struct i32_buf { int32_t *ptr; int32_t len; };
static bool alloc_i32s(void *data, int32_t len, int32_t **out)
{
	struct i32_buf *ib = (struct i32_buf *)data;
	if (len < 0 || len > 64)
		return false;
	ib->len = len;
	if (len == 0) { ib->ptr = NULL; *out = NULL; return true; }
	ib->ptr = (int32_t *)malloc((size_t)len * sizeof(int32_t));
	if (!ib->ptr) return false;
	*out = ib->ptr;
	return true;
}

static bool read_hat(const AParcel *in, struct face_hat *h)
{
	memset(h, 0, sizeof(*h));
	int32_t present = 0;
	if (AParcel_readInt32(in, &present) || !present)
		return false;
	int32_t start = AParcel_getDataPosition(in);
	int32_t sz = 0;
	if (AParcel_readInt32(in, &sz) || sz < 4)
		return false;
	int32_t end = start + sz;
	struct byte_buf mac = {0};
	if (AParcel_readInt64(in, &h->challenge) ||
	    AParcel_readInt64(in, &h->user_id) ||
	    AParcel_readInt64(in, &h->authenticator_id) ||
	    AParcel_readInt32(in, &h->type))
		return false;
	/* nested android.hardware.keymaster.Timestamp */
	int32_t ts_present = 0;
	if (AParcel_readInt32(in, &ts_present))
		return false;
	if (ts_present) {
		int32_t ts_start = AParcel_getDataPosition(in);
		int32_t ts_sz = 0;
		if (AParcel_readInt32(in, &ts_sz) || ts_sz < 4)
			return false;
		int32_t ts_end = ts_start + ts_sz;
		if (ts_sz > 4 && AParcel_readInt64(in, &h->timestamp_ms))
			return false;
		AParcel_setDataPosition(in, ts_end);
	}
	if (AParcel_readByteArray(in, &mac, alloc_bytes)) {
		free(mac.ptr);
		return false;
	}
	if (mac.len == 32 && mac.ptr) {
		memcpy(h->mac, mac.ptr, 32);
		h->mac_len = 32;
	}
	free(mac.ptr);
	AParcel_setDataPosition(in, end);
	return true;
}

static bool verify_hat(const struct face_hat *h, int64_t now, bool check_challenge,
		       const struct face_challenge *ch, int ch_n, int32_t user)
{
	if (h->mac_len != 32 || (h->type & FACE_HAT_PASSWORD) == 0)
		return false;
	if (now < h->timestamp_ms || now - h->timestamp_ms > FACE_HAT_MAX_AGE_MS)
		return false;
	if (check_challenge && !face_challenge_valid(ch, ch_n, user, h->challenge, now))
		return false;
	uint8_t msg[37], mac[32];
	unsigned int mac_len = 0;
	face_hat_message(h, msg);
	HMAC(EVP_sha256(), face_auth_key, 32, msg, sizeof(msg), mac, &mac_len);
	return mac_len == 32 && face_ct_eq(mac, h->mac, 32);
}

static void write_empty_hat(AParcel *p)
{
	static const int8_t empty_mac[1] = {0};
	AParcel_writeInt32(p, 1); /* non-null */
	int32_t s = begin_parcelable(p);
	AParcel_writeInt64(p, 0);
	AParcel_writeInt64(p, 0);
	AParcel_writeInt64(p, 0);
	AParcel_writeInt32(p, 0);
	/* nested android.hardware.keymaster.Timestamp */
	AParcel_writeInt32(p, 1);
	int32_t ts = begin_parcelable(p);
	AParcel_writeInt64(p, 0);
	end_parcelable(p, ts);
	AParcel_writeByteArray(p, empty_mac, 0);
	end_parcelable(p, s);
}

static void write_base_frame(AParcel *p, int8_t acq, int32_t vendor)
{
	AParcel_writeInt32(p, 1);
	int32_t s = begin_parcelable(p);
	AParcel_writeByte(p, acq);
	AParcel_writeInt32(p, vendor);
	AParcel_writeFloat(p, 0.0f);
	AParcel_writeFloat(p, 0.0f);
	AParcel_writeFloat(p, 0.0f);
	AParcel_writeBool(p, true);
	end_parcelable(p, s);
}

/* ---- Globals & worker queue ---- */
static AIBinder_Class *face_cls, *session_cls, *cb_cls, *cancel_cls;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;

struct session {
	AIBinder *cb;
	int32_t user;
	struct face_user_state st;
	int refs;
	bool closed;
};

enum op_kind {
	OP_GEN_CHALLENGE, OP_REVOKE_CHALLENGE, OP_ENROLL, OP_AUTH, OP_DETECT,
	OP_ENUM, OP_REMOVE, OP_GET_FEATURES, OP_SET_FEATURE, OP_GET_AUTHID,
	OP_INVAL_AUTHID, OP_RESET_LOCKOUT, OP_CLOSE,
};

struct op {
	struct op *next;
	struct session *ss;
	enum op_kind kind;
	int64_t val;
	struct face_hat hat;
	int32_t ids[16];
	int n_ids;
	int8_t feature;
	bool enabled;
	volatile bool cancelled;
};

static struct session *active = NULL;
static struct op *q_head = NULL, *q_tail = NULL;
static struct op *cur_op = NULL;
static struct face_challenge challenges[FACE_MAX_CHALLENGES];
static int n_challenges = 0;
static struct face_lockout_clock lockouts[4];

static int64_t timed_left_locked(int32_t user)
{
	int64_t now = now_ms();
	for (int i = 0; i < 4; i++) {
		if (lockouts[i].user == user && lockouts[i].until_ms > now)
			return lockouts[i].until_ms - now;
	}
	return 0;
}

static void set_timed_locked(int32_t user, int64_t until_ms)
{
	int slot = 0;
	for (int i = 0; i < 4; i++) {
		if (lockouts[i].user == user) { slot = i; break; }
		if (lockouts[i].until_ms == 0) slot = i;
	}
	lockouts[slot].user = user;
	lockouts[slot].until_ms = until_ms;
}

static void session_unref_locked(struct session *ss)
{
	if (--ss->refs == 0) {
		if (ss->cb) AIBinder_decStrong(ss->cb);
		free(ss);
	}
}

static void enqueue(struct session *ss, struct op *op)
{
	pthread_mutex_lock(&mu);
	ss->refs++;
	op->ss = ss;
	op->next = NULL;
	if (q_tail) q_tail->next = op; else q_head = op;
	q_tail = op;
	pthread_cond_signal(&cv);
	pthread_mutex_unlock(&mu);
}

/* ---- Callback helpers ---- */
static void cb_begin(struct session *ss, transaction_code_t code, AParcel **in)
{
	if (AIBinder_prepareTransaction(ss->cb, in) != STATUS_OK) {
		*in = NULL;
		return;
	}
	(void)code;
}

static void cb_send(struct session *ss, transaction_code_t code, AParcel **in)
{
	if (!*in) return;
	AParcel *out = NULL;
	AIBinder_transact(ss->cb, code, in, &out, 0);
	if (out) AParcel_delete(out);
}

static void cb_i64(struct session *ss, transaction_code_t code, int64_t v)
{
	AParcel *in = NULL;
	cb_begin(ss, code, &in);
	if (in) { AParcel_writeInt64(in, v); cb_send(ss, code, &in); }
}

static void cb_error(struct session *ss, int8_t err, int32_t vendor)
{
	AParcel *in = NULL;
	cb_begin(ss, CB_ERROR, &in);
	if (in) { AParcel_writeByte(in, err); AParcel_writeInt32(in, vendor); cb_send(ss, CB_ERROR, &in); }
}

static void cb_simple(struct session *ss, transaction_code_t code)
{
	AParcel *in = NULL;
	cb_begin(ss, code, &in);
	if (in) cb_send(ss, code, &in);
}

static void cb_enroll_progress(struct session *ss, int32_t id, int32_t remaining)
{
	AParcel *in = NULL;
	cb_begin(ss, CB_ENROLL_PROGRESS, &in);
	if (in) { AParcel_writeInt32(in, id); AParcel_writeInt32(in, remaining); cb_send(ss, CB_ENROLL_PROGRESS, &in); }
}

static void cb_enroll_frame(struct session *ss, int8_t acq)
{
	AParcel *in = NULL;
	cb_begin(ss, CB_ENROLL_FRAME, &in);
	if (in) {
		AParcel_writeInt32(in, 1);
		int32_t s = begin_parcelable(in);
		AParcel_writeInt32(in, 0); /* null cell */
		AParcel_writeByte(in, 0);  /* stage: FIRST_FRAME_RECEIVED */
		write_base_frame(in, acq, 0);
		end_parcelable(in, s);
		cb_send(ss, CB_ENROLL_FRAME, &in);
	}
}

static void cb_auth_frame(struct session *ss, int8_t acq)
{
	AParcel *in = NULL;
	cb_begin(ss, CB_AUTH_FRAME, &in);
	if (in) {
		AParcel_writeInt32(in, 1);
		int32_t s = begin_parcelable(in);
		write_base_frame(in, acq, 0);
		end_parcelable(in, s);
		cb_send(ss, CB_AUTH_FRAME, &in);
	}
}

/* ---- Worker ---- */
static void run_op(struct op *op)
{
	struct session *ss = op->ss;
	int64_t now = now_ms();

	switch (op->kind) {
	case OP_GEN_CHALLENGE: {
		int64_t ch = 0;
		arc4random_buf(&ch, sizeof(ch));
		if (ch == 0) ch = 1;
		pthread_mutex_lock(&mu);
		if (n_challenges < FACE_MAX_CHALLENGES) {
			challenges[n_challenges].user = ss->user;
			challenges[n_challenges].value = ch;
			challenges[n_challenges].issued_ms = now;
			n_challenges++;
		} else {
			memmove(challenges, challenges + 1, sizeof(challenges[0]) * (FACE_MAX_CHALLENGES - 1));
			challenges[FACE_MAX_CHALLENGES - 1].user = ss->user;
			challenges[FACE_MAX_CHALLENGES - 1].value = ch;
			challenges[FACE_MAX_CHALLENGES - 1].issued_ms = now;
		}
		pthread_mutex_unlock(&mu);
		cb_i64(ss, CB_CHALLENGE_GENERATED, ch);
		break;
	}
	case OP_REVOKE_CHALLENGE:
		pthread_mutex_lock(&mu);
		for (int i = 0; i < n_challenges; i++) {
			if (challenges[i].user == ss->user && challenges[i].value == op->val) {
				challenges[i].value = 0;
				break;
			}
		}
		pthread_mutex_unlock(&mu);
		cb_i64(ss, CB_CHALLENGE_REVOKED, op->val);
		break;
	case OP_ENROLL: {
		pthread_mutex_lock(&mu);
		bool ok_hat = verify_hat(&op->hat, now, true, challenges, n_challenges, ss->user);
		pthread_mutex_unlock(&mu);
		if (!ok_hat) {
			uint8_t msg[37], mac[32];
			unsigned int mac_len = 0;
			face_hat_message(&op->hat, msg);
			HMAC(EVP_sha256(), face_auth_key, 32, msg, sizeof(msg), mac, &mac_len);
			bool hmac_ok = (op->hat.mac_len == 32 && mac_len == 32 && face_ct_eq(mac, op->hat.mac, 32));
			pthread_mutex_lock(&mu);
			bool ch_ok = face_challenge_valid(challenges, n_challenges, ss->user, op->hat.challenge, now);
			pthread_mutex_unlock(&mu);
			LOGW("enroll u%d rejected: invalid HAT (mac_len=%d type=%d ts=%ld now=%ld ch=%ld ch_ok=%d hmac_ok=%d n_ch=%d)",
			     ss->user, op->hat.mac_len, op->hat.type, (long)op->hat.timestamp_ms, (long)now,
			     (long)op->hat.challenge, ch_ok ? 1 : 0, hmac_ok ? 1 : 0, n_challenges);
			cb_error(ss, ERR_UNABLE_TO_PROCESS, 0);
			break;
		}
		if (ss->st.n >= FACE_MAX_ENROLL) {
			cb_error(ss, ERR_NO_SPACE, 0);
			break;
		}
		int32_t new_id = 1;
		arc4random_buf(&new_id, sizeof(new_id));
		if (new_id <= 0) new_id = -new_id + 1;
		float tmp_feats[FACE_MAX_SUBTEMPLATES][FACE_FEAT_DIM];
		int captured = 0, bad_frames = 0;
		bool failed = false;
		LOGI("enroll u%d: starting %d-frame IR capture (id=%d)", ss->user, FACE_MAX_SUBTEMPLATES, new_id);
		while (captured < FACE_MAX_SUBTEMPLATES) {
			struct ir_capture_result cap;
			int rc = ir_capture_pair(&cap, &op->cancelled, false);
			if (op->cancelled) {
				cb_error(ss, ERR_CANCELED, 0);
				failed = true;
				break;
			}
			if (rc != 0) {
				LOGE("enroll u%d: ir_capture_pair failed %d", ss->user, rc);
				cb_error(ss, ERR_HW_UNAVAILABLE, 0);
				failed = true;
				break;
			}
			LOGI("enroll u%d: step=%d/%d expo=%d p95=%d live=%d nn=%d score=%.3f eye=(%.2f,%.2f) %dms",
			     ss->user, captured + 1, FACE_MAX_SUBTEMPLATES, cap.expo, cap.roi_p95,
			     cap.liveness_ok, cap.nn_rc, cap.nn.face_score, cap.nn.eye_l, cap.nn.eye_r, cap.nn.infer_ms);
			if (!cap.liveness_ok || cap.nn_rc != FACE_NN_OK) {
				cb_enroll_frame(ss, !cap.liveness_ok ? ACQ_TOO_DARK : ACQ_NOT_DETECTED);
				bad_frames++;
				if (bad_frames >= 4) {
					cb_error(ss, ERR_UNABLE_TO_PROCESS, 0);
					failed = true;
					break;
				}
				for (int w = 0; w < 6 && !op->cancelled; w++)
					usleep(50 * 1000);
				continue;
			}
			memcpy(tmp_feats[captured], cap.nn.feat, sizeof(cap.nn.feat));
			captured++;
			cb_enroll_frame(ss, ACQ_GOOD);
			if (captured < FACE_MAX_SUBTEMPLATES) {
				cb_enroll_progress(ss, new_id, FACE_MAX_SUBTEMPLATES - captured);
				for (int w = 0; w < 9 && !op->cancelled; w++)
					usleep(50 * 1000);
				if (op->cancelled) {
					cb_error(ss, ERR_CANCELED, 0);
					failed = true;
					break;
				}
			}
		}
		if (failed)
			break;
		ss->st.n = 1;
		ss->st.id = new_id;
		ss->st.n_feats = FACE_MAX_SUBTEMPLATES;
		memcpy(ss->st.feats, tmp_feats, sizeof(tmp_feats));
		ss->st.failed = 0;
		ss->st.permanent = false;
		st_save(&ss->st);
		cb_enroll_progress(ss, new_id, 0);
		LOGI("enroll u%d: enrolled id=%d (%d x 128-D SFace)", ss->user, new_id, FACE_MAX_SUBTEMPLATES);
		break;
	}
	case OP_AUTH: {
		if (ss->st.n == 0) {
			cb_error(ss, ERR_UNABLE_TO_PROCESS, 0);
			break;
		}
		pthread_mutex_lock(&mu);
		int64_t left = timed_left_locked(ss->user);
		pthread_mutex_unlock(&mu);
		if (ss->st.permanent) {
			cb_simple(ss, CB_LOCKOUT_PERMANENT);
			break;
		}
		if (left > 0) {
			cb_i64(ss, CB_LOCKOUT_TIMED, left);
			break;
		}
		struct ir_capture_result cap;
		bool req_eyes = ss->st.feat_require_attention;
		int rc = ir_capture_pair(&cap, &op->cancelled, req_eyes);
		if (!op->cancelled && rc == 0 && cap.liveness_ok && cap.nn_rc == FACE_NN_EYES_CLOSED) {
			/* Retry once after 150ms so a natural blink does not cause an instant reject. */
			for (int w = 0; w < 3 && !op->cancelled; w++)
				usleep(50 * 1000);
			if (!op->cancelled)
				rc = ir_capture_pair(&cap, &op->cancelled, req_eyes);
		}
		if (op->cancelled) {
			cb_error(ss, ERR_CANCELED, 0);
			break;
		}
		if (rc != 0) {
			LOGE("auth u%d: ir_capture_pair failed %d", ss->user, rc);
			cb_error(ss, ERR_HW_UNAVAILABLE, 0);
			break;
		}
		float sim = (cap.liveness_ok && cap.nn_rc == FACE_NN_OK)
			? face_best_cosine(&ss->st, cap.nn.feat) : 0.0f;
		LOGI("auth u%d: expo=%d p95=%d mean_on=%.1f mean_off=%.1f live=%d nn=%d score=%.3f rot=%d sc=%.1f eye=(%.2f,%.2f) req_eyes=%d tpl=%d sim=%.3f %dms",
		     ss->user, cap.expo, cap.roi_p95, cap.mean_on, cap.mean_off, cap.liveness_ok, cap.nn_rc,
		     cap.nn.face_score, cap.nn.rot, cap.nn.det_scale, cap.nn.eye_l, cap.nn.eye_r, req_eyes ? 1 : 0, ss->st.n_feats, sim, cap.nn.infer_ms);
		if (!cap.liveness_ok) {
			cb_auth_frame(ss, ACQ_TOO_DARK);
		} else if (cap.nn_rc == FACE_NN_NO_FACE) {
			cb_auth_frame(ss, ACQ_NOT_DETECTED);
		} else if (cap.nn_rc == FACE_NN_EYES_CLOSED) {
			cb_auth_frame(ss, ACQ_POOR_GAZE);
		}
		if (cap.liveness_ok && cap.nn_rc == FACE_NN_OK && sim >= FACE_MATCH_MIN_COSINE) {
			int64_t until = 0;
			face_record_success(&ss->st, &until);
			st_save(&ss->st);
			pthread_mutex_lock(&mu);
			set_timed_locked(ss->user, 0);
			pthread_mutex_unlock(&mu);
			cb_auth_frame(ss, 1 /* GOOD */);
			AParcel *in = NULL;
			cb_begin(ss, CB_AUTH_SUCCEEDED, &in);
			if (in) {
				AParcel_writeInt32(in, ss->st.id);
				write_empty_hat(in);
				cb_send(ss, CB_AUTH_SUCCEEDED, &in);
			}
		} else {
			int64_t until = 0;
			int lk = face_record_failure(&ss->st, now, &until);
			st_save(&ss->st);
			cb_simple(ss, CB_AUTH_FAILED);
			if (lk == 2) {
				cb_simple(ss, CB_LOCKOUT_PERMANENT);
			} else if (lk == 1) {
				pthread_mutex_lock(&mu);
				set_timed_locked(ss->user, until);
				pthread_mutex_unlock(&mu);
				cb_i64(ss, CB_LOCKOUT_TIMED, FACE_LOCKOUT_TIMED_MS);
			}
		}
		break;
	}
	case OP_DETECT:
		cb_simple(ss, CB_INTERACTION_DETECTED);
		break;
	case OP_ENUM: {
		AParcel *in = NULL;
		cb_begin(ss, CB_ENROLLMENTS_ENUMERATED, &in);
		if (in) {
			int32_t arr[1] = { ss->st.id };
			AParcel_writeInt32Array(in, arr, ss->st.n);
			cb_send(ss, CB_ENROLLMENTS_ENUMERATED, &in);
		}
		break;
	}
	case OP_REMOVE: {
		int32_t rem[1] = {0}; int rn = 0;
		for (int i = 0; i < op->n_ids; i++) {
			if (ss->st.n && op->ids[i] == ss->st.id) {
				rem[rn++] = ss->st.id;
				ss->st.n = 0;
				ss->st.id = 0;
				ss->st.n_feats = 0;
				memset(ss->st.feats, 0, sizeof(ss->st.feats));
				st_save(&ss->st);
			}
		}
		AParcel *in = NULL;
		cb_begin(ss, CB_ENROLLMENTS_REMOVED, &in);
		if (in) {
			AParcel_writeInt32Array(in, rem, rn);
			cb_send(ss, CB_ENROLLMENTS_REMOVED, &in);
		}
		break;
	}
	case OP_GET_FEATURES: {
		/* FaceGetFeatureClient sizes its arrays from the initial map (size 1: REQUIRE_ATTENTION only). */
		int8_t f[1] = {0}; int fn = 0;
		if (ss->st.feat_require_attention) f[fn++] = 0;
		AParcel *in = NULL;
		cb_begin(ss, CB_FEATURES_RETRIEVED, &in);
		if (in) {
			AParcel_writeByteArray(in, f, fn);
			cb_send(ss, CB_FEATURES_RETRIEVED, &in);
		}
		break;
	}
	case OP_SET_FEATURE: {
		if (op->feature == 0) ss->st.feat_require_attention = op->enabled;
		else if (op->feature == 1) ss->st.feat_require_diverse_poses = op->enabled;
		st_save(&ss->st);
		AParcel *in = NULL;
		cb_begin(ss, CB_FEATURE_SET, &in);
		if (in) { AParcel_writeByte(in, op->feature); cb_send(ss, CB_FEATURE_SET, &in); }
		break;
	}
	case OP_GET_AUTHID:
		cb_i64(ss, CB_AUTHID_RETRIEVED, 0); /* WEAK sensor */
		break;
	case OP_INVAL_AUTHID:
		cb_i64(ss, CB_AUTHID_INVALIDATED, 0);
		break;
	case OP_RESET_LOCKOUT:
		if (verify_hat(&op->hat, now, false, NULL, 0, ss->user)) {
			int64_t until = 0;
			face_record_success(&ss->st, &until);
			st_save(&ss->st);
			pthread_mutex_lock(&mu);
			set_timed_locked(ss->user, 0);
			pthread_mutex_unlock(&mu);
			cb_simple(ss, CB_LOCKOUT_CLEARED);
		} else {
			cb_error(ss, ERR_UNABLE_TO_PROCESS, 0);
		}
		break;
	case OP_CLOSE:
		pthread_mutex_lock(&mu);
		ss->closed = true;
		if (active == ss) { active = NULL; session_unref_locked(ss); }
		pthread_mutex_unlock(&mu);
		cb_simple(ss, CB_SESSION_CLOSED);
		break;
	}
}

static void *worker(void *arg)
{
	(void)arg;
	for (;;) {
		pthread_mutex_lock(&mu);
		while (!q_head)
			pthread_cond_wait(&cv, &mu);
		struct op *op = q_head;
		q_head = op->next;
		if (!q_head) q_tail = NULL;
		cur_op = op;
		pthread_mutex_unlock(&mu);

		run_op(op);

		pthread_mutex_lock(&mu);
		cur_op = NULL;
		session_unref_locked(op->ss);
		pthread_mutex_unlock(&mu);
		free(op);
	}
	return NULL;
}

/* ---- Binder callbacks ---- */
static void *on_create(void *args) { return args; }
static void on_destroy_none(void *p) { (void)p; }
static void on_destroy_free(void *p) { free(p); }
static void session_destroy(void *p)
{
	pthread_mutex_lock(&mu);
	session_unref_locked((struct session *)p);
	pthread_mutex_unlock(&mu);
}
static binder_status_t no_transact(AIBinder *b, transaction_code_t c, const AParcel *i, AParcel *o)
{
	(void)b; (void)c; (void)i; (void)o; return STATUS_UNKNOWN_TRANSACTION;
}

static binder_status_t cancel_transact(AIBinder *b, transaction_code_t c, const AParcel *i, AParcel *o)
{
	(void)i;
	if (AIBinder_getCallingUid() != AID_SYSTEM)
		return STATUS_PERMISSION_DENIED;
	if (c == 1) {
		struct op **slot = (struct op **)AIBinder_getUserData(b);
		if (slot && *slot) (*slot)->cancelled = true;
		write_ok_header(o);
		return STATUS_OK;
	}
	return STATUS_UNKNOWN_TRANSACTION;
}

static binder_status_t queue_cancelable(struct session *ss, struct op *op, AParcel *out)
{
	struct op **slot = (struct op **)malloc(sizeof(*slot));
	if (!slot) { free(op); return STATUS_BAD_VALUE; }
	*slot = op;
	AIBinder *cb = AIBinder_new(cancel_cls, slot);
	if (!cb) { free(slot); free(op); return STATUS_BAD_VALUE; }
	AIBinder_markVintfStability(cb);
	enqueue(ss, op);
	write_ok_header(out);
	binder_status_t r = AParcel_writeStrongBinder(out, cb);
	AIBinder_decStrong(cb);
	return r;
}

static binder_status_t session_transact(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out)
{
	if (AIBinder_getCallingUid() != AID_SYSTEM)
		return STATUS_PERMISSION_DENIED;
	struct session *ss = (struct session *)AIBinder_getUserData(b);
	if (!ss) return STATUS_BAD_VALUE;

	switch (code) {
	case 1: { /* generateChallenge */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_GEN_CHALLENGE;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 2: { /* revokeChallenge(long) */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_REVOKE_CHALLENGE;
		AParcel_readInt64(in, &op->val);
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 3: { /* getEnrollmentConfig(byte) -> EnrollmentStageConfig[] */
		write_ok_header(out);
		AParcel_writeInt32(out, 1); /* 1 config */
		AParcel_writeInt32(out, 1); /* non-null element */
		int32_t s = begin_parcelable(out);
		AParcel_writeByte(out, 0);  /* stage: FIRST_FRAME_RECEIVED */
		AParcel_writeInt32(out, 0); /* 0 cells */
		end_parcelable(out, s);
		return STATUS_OK;
	}
	case 4:   /* enroll(hat, type, features, previewSurface) */
	case 16: { /* enrollWithContext */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_ENROLL;
		read_hat(in, &op->hat);
		return queue_cancelable(ss, op, out);
	}
	case 19: { /* enrollWithOptions(FaceEnrollOptions) */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_ENROLL;
		int32_t present = 0, sz = 0;
		if (AParcel_readInt32(in, &present) == STATUS_OK && present) {
			if (AParcel_readInt32(in, &sz) == STATUS_OK && sz >= 4)
				read_hat(in, &op->hat);
		}
		return queue_cancelable(ss, op, out);
	}
	case 5:   /* authenticate(long) */
	case 15: { /* authenticateWithContext */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_AUTH;
		AParcel_readInt64(in, &op->val);
		return queue_cancelable(ss, op, out);
	}
	case 6:   /* detectInteraction */
	case 17: { /* detectInteractionWithContext */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_DETECT;
		return queue_cancelable(ss, op, out);
	}
	case 7: { /* enumerateEnrollments */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_ENUM;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 8: { /* removeEnrollments(int[]) */
		struct i32_buf ib = {0};
		AParcel_readInt32Array(in, &ib, alloc_i32s);
		struct op *op = calloc(1, sizeof(*op));
		if (!op) { free(ib.ptr); return STATUS_BAD_VALUE; }
		op->kind = OP_REMOVE;
		op->n_ids = ib.len < 16 ? ib.len : 16;
		for (int i = 0; i < op->n_ids; i++) op->ids[i] = ib.ptr[i];
		free(ib.ptr);
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 9: { /* getFeatures */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_GET_FEATURES;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 10: { /* setFeature(hat, byte feature, bool enabled) */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_SET_FEATURE;
		read_hat(in, &op->hat);
		AParcel_readByte(in, &op->feature);
		AParcel_readBool(in, &op->enabled);
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 11: { /* getAuthenticatorId */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_GET_AUTHID;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 12: { /* invalidateAuthenticatorId */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_INVAL_AUTHID;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 13: { /* resetLockout(hat) */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_RESET_LOCKOUT;
		read_hat(in, &op->hat);
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 14: { /* close */
		struct op *op = calloc(1, sizeof(*op));
		if (!op) return STATUS_BAD_VALUE;
		op->kind = OP_CLOSE;
		enqueue(ss, op);
		write_ok_header(out);
		return STATUS_OK;
	}
	case 18: /* onContextChanged */
		write_ok_header(out);
		return STATUS_OK;
	case 0xffffff:
		write_ok_header(out);
		return AParcel_writeInt32(out, FACE_VERSION);
	case 0xfffffe:
		write_ok_header(out);
		return AParcel_writeString(out, FACE_HASH, sizeof(FACE_HASH) - 1);
	default:
		return STATUS_UNKNOWN_TRANSACTION;
	}
}

static binder_status_t write_sensor_props(AParcel *out)
{
	write_ok_header(out);
	AParcel_writeInt32(out, 1); /* 1 SensorProps */
	AParcel_writeInt32(out, 1); /* non-null SensorProps */
	int32_t s = begin_parcelable(out);
	/* CommonProps */
	AParcel_writeInt32(out, 1);
	int32_t c = begin_parcelable(out);
	AParcel_writeInt32(out, SENSOR_ID);
	AParcel_writeByte(out, STRENGTH_WEAK);
	AParcel_writeInt32(out, FACE_MAX_ENROLL);
	AParcel_writeInt32(out, 0); /* 0 ComponentInfo */
	end_parcelable(out, c);
	/* Face SensorProps fields (exact framework.jar order) */
	AParcel_writeByte(out, SENSOR_TYPE_IR);
	AParcel_writeBool(out, false); /* halControlsPreview */
	AParcel_writeInt32(out, 0);    /* previewDisplayId */
	AParcel_writeInt32(out, IR_WIDTH);
	AParcel_writeInt32(out, IR_HEIGHT);
	AParcel_writeFloat(out, 0.0f); /* enrollTranslationX */
	AParcel_writeFloat(out, 0.0f); /* enrollTranslationY */
	AParcel_writeFloat(out, 1.0f); /* enrollPreviewScale */
	AParcel_writeBool(out, false); /* supportsDetectInteraction */
	end_parcelable(out, s);
	return STATUS_OK;
}

static binder_status_t create_session(const AParcel *in, AParcel *out)
{
	int32_t sensor_id = -1, user = -1;
	AIBinder *cb = NULL, *b;
	binder_status_t r;
	if ((r = AParcel_readInt32(in, &sensor_id)) ||
	    (r = AParcel_readInt32(in, &user)) ||
	    (r = AParcel_readStrongBinder(in, &cb)))
		return r;
	if (sensor_id != SENSOR_ID || user < 0 || !cb || !AIBinder_associateClass(cb, cb_cls)) {
		LOGE("createSession(%d, %d) refused", sensor_id, user);
		if (cb) AIBinder_decStrong(cb);
		return STATUS_BAD_VALUE;
	}
	struct session *ss = calloc(1, sizeof(*ss));
	if (!ss) { AIBinder_decStrong(cb); return STATUS_BAD_VALUE; }
	ss->cb = cb; ss->user = user; ss->refs = 2;
	st_load(&ss->st, user);
	b = AIBinder_new(session_cls, ss);
	if (!b) { AIBinder_decStrong(cb); free(ss); return STATUS_BAD_VALUE; }
	AIBinder_markVintfStability(b);

	pthread_mutex_lock(&mu);
	struct session *old = active;
	active = ss;
	if (old) {
		old->closed = true;
		if (cur_op && cur_op->ss == old) cur_op->cancelled = true;
		session_unref_locked(old);
	}
	pthread_mutex_unlock(&mu);
	LOGI("session created for user %d (%d enrollments)", user, ss->st.n);

	write_ok_header(out);
	r = AParcel_writeStrongBinder(out, b);
	AIBinder_decStrong(b);
	return r;
}

static binder_status_t face_transact(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out)
{
	(void)b;
	if (AIBinder_getCallingUid() != AID_SYSTEM)
		return STATUS_PERMISSION_DENIED;
	switch (code) {
	case 1: return write_sensor_props(out);
	case 2: return create_session(in, out);
	case 0xffffff:
		write_ok_header(out);
		return AParcel_writeInt32(out, FACE_VERSION);
	case 0xfffffe:
		write_ok_header(out);
		return AParcel_writeString(out, FACE_HASH, sizeof(FACE_HASH) - 1);
	default:
		return STATUS_UNKNOWN_TRANSACTION;
	}
}

int main(int argc, char **argv, char **envp)
{
	(void)envp;
	for (int i = 1; i + 1 < argc; i++) {
		if (strcmp(argv[i], "--log") == 0) {
			log_fd = open(argv[i + 1], O_WRONLY | O_CREAT | O_APPEND, 0644);
			i++;
		}
	}
	mkdir(DATA_DIR, 0770);
	LOGI("gbos_face starting (AIDL V%d, hash %s)", FACE_VERSION, FACE_HASH);

	bool found = false;
	for (int i = 0; i < 10; i++) {
		if (ir_probe_sensor()) { found = true; break; }
		LOGW("IR sensor vd55g not found on %s (attempt %d/10)", IR_DEFAULT_MEDIA, i + 1);
		usleep(2 * 1000 * 1000);
	}
	if (!found) {
		LOGE("no vd55g IR sensor found, not registering " FACE_INSTANCE);
		return 1;
	}
	LOGI("IR sensor vd55g detected on %s", IR_DEFAULT_MEDIA);
	if (nn_init("/postinstall/gbos/face_models") != 0)
		LOGW("face_nn init failed; face auth will return errors until models are installed");

	ABinderProcess_setThreadPoolMaxThreadCount(0);
	face_cls = AIBinder_Class_define(FACE_DESCRIPTOR, on_create, on_destroy_none, face_transact);
	session_cls = AIBinder_Class_define(SESSION_DESCRIPTOR, on_create, session_destroy, session_transact);
	cb_cls = AIBinder_Class_define(CALLBACK_DESCRIPTOR, on_create, on_destroy_none, no_transact);
	cancel_cls = AIBinder_Class_define(CANCEL_DESCRIPTOR, on_create, on_destroy_free, cancel_transact);
	pthread_t t;
	if (pthread_create(&t, NULL, worker, NULL) != 0) {
		LOGE("worker pthread_create failed: %d", errno);
		return 1;
	}
	AIBinder *binder = AIBinder_new(face_cls, NULL);
	AIBinder_markVintfStability(binder);
	int32_t ex = AServiceManager_addService(binder, FACE_INSTANCE);
	if (ex != 0) {
		LOGE("addService(%s) failed: %d", FACE_INSTANCE, ex);
		return 1;
	}
	LOGI("registered %s", FACE_INSTANCE);
	ABinderProcess_joinThreadPool();
	return 0;
}

static const structors_array_t structors;
int start_main(void *raw_args) __asm__("face_start_main");
__attribute__((used)) int start_main(void *raw_args)
{
	__libc_init(raw_args, NULL, main, &structors);
}
__asm__(".text\n.globl _start\n.type _start,@function\n_start:\n"
	"  xorl %ebp, %ebp\n  movq %rsp, %rdi\n  andq $-16, %rsp\n  call face_start_main\n  hlt\n");
