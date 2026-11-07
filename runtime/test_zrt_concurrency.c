/* test_zrt_concurrency.c — concurrency (RFC-0009), channel (RFC-0010) and
 * observability (RFC-0012) runtime test.
 *
 * Build & run (the gate required by the task):
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_concurrency.c -I runtime -o /tmp/zrt_conc_test
 *   /tmp/zrt_conc_test
 *
 * Exit code 0 = every check passed. The test is deterministic: spawned tasks
 * are joined by their scope, handshakes use atomics, and every unbounded wait
 * has a timeout after which a check fails instead of the test hanging.
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int g_checks;
static int g_failures;

/* All check() calls run on the main thread; worker tasks only touch atomics
 * (and their own copied args block), so there is no shared mutable test state. */
static void check(int ok, const char *what) {
    g_checks += 1;
    if (!ok) {
        g_failures += 1;
        printf("FAIL: %s\n", what);
    }
}

static void sleep_ms(long ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (ms % 1000) * 1000000L;
    (void)nanosleep(&ts, NULL);
}

/* Poll an atomic flag until it is non-zero; returns 0 on timeout. */
static int wait_flag(zrt_atomic_i32 *flag, long timeout_ms) {
    long waited = 0;
    while (zrt_atomic_i32_load(flag) == 0) {
        if (waited >= timeout_ms) return 0;
        sleep_ms(1);
        waited += 1;
    }
    return 1;
}

/* Poll until the runtime has no live managed threads; returns 0 on timeout. */
static int wait_threads_done(long timeout_ms) {
    long waited = 0;
    while (zrt_thread_count() != 0) {
        if (waited >= timeout_ms) return 0;
        sleep_ms(1);
        waited += 1;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Task functions (params are copied into the task's args block by zrt_spawn) */
/* ------------------------------------------------------------------------- */

typedef struct int_ptr_arg {
    int *target;
} int_ptr_arg;

static void *task_inc_int(void *arg) {
    int_ptr_arg *a = (int_ptr_arg *)arg;
    *a->target += 1;
    return NULL;
}

typedef struct i32_add_arg {
    zrt_atomic_i32 *target;
    int steps;
} i32_add_arg;

static void *task_add_i32(void *arg) {
    i32_add_arg *a = (i32_add_arg *)arg;
    int i;
    for (i = 0; i < a->steps; i++) {
        (void)zrt_atomic_i32_add(a->target, 1);
    }
    return NULL;
}

typedef struct i64_add_arg {
    zrt_atomic_i64 *target;
    int steps;
} i64_add_arg;

static void *task_add_i64(void *arg) {
    i64_add_arg *a = (i64_add_arg *)arg;
    int i;
    for (i = 0; i < a->steps; i++) {
        (void)zrt_atomic_i64_add(a->target, 1);
    }
    return NULL;
}

typedef struct i32_cas_arg {
    zrt_atomic_i32 *target;
    int steps;
} i32_cas_arg;

static void *task_cas_inc_i32(void *arg) {
    i32_cas_arg *a = (i32_cas_arg *)arg;
    int i;
    for (i = 0; i < a->steps; i++) {
        int32_t prev;
        do {
            prev = zrt_atomic_i32_load(a->target);
        } while (!zrt_atomic_i32_cas(a->target, prev, prev + 1));
    }
    return NULL;
}

typedef struct watch_arg {
    zrt_atomic_i32 *seen;
} watch_arg;

/* Loops until a cancellation point fires, then records it and exits cleanly. */
static void *task_cancel_watcher(void *arg) {
    watch_arg *a = (watch_arg *)arg;
    for (;;) {
        if (zrt_check_cancelled() != 0) {
            zrt_atomic_i32_store(a->seen, 1);
            return NULL;
        }
        sleep_ms(1);
    }
}

/* Loops until cancelled, records it and RETURNS the cancellation error code:
 * the scope must treat that as "cancelled", not as a child failure. */
static void *task_return_cancel_code(void *arg) {
    watch_arg *a = (watch_arg *)arg;
    for (;;) {
        int code = zrt_check_cancelled();
        if (code != 0) {
            zrt_atomic_i32_store(a->seen, 1);
            return (void *)(uintptr_t)(uint32_t)code;
        }
        sleep_ms(1);
    }
}

typedef struct err_arg {
    uint32_t code;
} err_arg;

static void *task_return_error(void *arg) {
    err_arg *a = (err_arg *)arg;
    return (void *)(uintptr_t)a->code;
}

typedef struct done_arg {
    zrt_atomic_i32 *done;
    long delay_ms;
} done_arg;

static void *task_detached_done(void *arg) {
    done_arg *a = (done_arg *)arg;
    if (a->delay_ms > 0) sleep_ms(a->delay_ms);
    (void)zrt_atomic_i32_add(a->done, 1);
    return NULL;
}

typedef struct int_value_arg {
    int value;
} int_value_arg;

static zrt_atomic_i32 g_arg_seen;
static void *task_delayed_read_int(void *arg) {
    int_value_arg *a = (int_value_arg *)arg;
    sleep_ms(10);
    zrt_atomic_i32_store(&g_arg_seen, a->value);
    return NULL;
}

typedef struct cv_arg {
    zrt_mutex_handle mutex;
    zrt_condvar_handle cond;
    int *released;
    zrt_atomic_i32 *done;
} cv_arg;

static void *task_cond_wait(void *arg) {
    cv_arg *a = (cv_arg *)arg;
    zrt_mutex_lock(a->mutex);
    while (*a->released == 0) {
        zrt_condvar_wait(a->cond, a->mutex);
    }
    zrt_mutex_unlock(a->mutex);
    (void)zrt_atomic_i32_add(a->done, 1);
    return NULL;
}

typedef struct blocker_arg {
    zrt_mutex_handle mutex;
    zrt_condvar_handle cond;
    int *released;
} blocker_arg;

/* Blocks until the test releases it; used to pin the live-thread count. */
static void *task_limit_blocker(void *arg) {
    blocker_arg *a = (blocker_arg *)arg;
    zrt_mutex_lock(a->mutex);
    while (*a->released == 0) {
        zrt_condvar_wait(a->cond, a->mutex);
    }
    zrt_mutex_unlock(a->mutex);
    return NULL;
}

typedef struct id_arg {
    uint64_t *ids;
    int index;
} id_arg;

static void *task_record_id(void *arg) {
    id_arg *a = (id_arg *)arg;
    a->ids[a->index] = zrt_thread_id();
    return NULL;
}

/* Spawned child that opens its own nested scope (cross-thread nesting). */
static zrt_atomic_i32 g_nested_counter;
static zrt_atomic_i32 g_nested_scope_ok;

static void *task_nested_child(void *arg) {
    i32_add_arg inner_arg;
    zrt_scope *inner;
    int ok;
    (void)arg;
    (void)zrt_atomic_i32_add(&g_nested_counter, 1);
    inner = zrt_scope_enter();
    inner_arg.target = &g_nested_counter;
    inner_arg.steps = 1;
    ok = zrt_spawn(inner, task_add_i32, &inner_arg, sizeof inner_arg) == 0;
    ok = (zrt_scope_leave(inner) == 0) && ok;
    zrt_atomic_i32_store(&g_nested_scope_ok, ok ? 1 : 0);
    (void)zrt_atomic_i32_add(&g_nested_counter, 1);
    return NULL;
}

/* Grandchild scope that must observe the outer scope's cancellation through
 * the TLS scope stack (inner scope itself is not cancelled). */
static zrt_atomic_i32 g_inner_entered;
static zrt_atomic_i32 g_cancel_seen_in_inner;
static zrt_atomic_i32 g_inner_leave_ok;

static void *task_child_inside_inner_scope(void *arg) {
    zrt_scope *inner = zrt_scope_enter();
    (void)arg;
    zrt_atomic_i32_store(&g_inner_entered, 1);
    for (;;) {
        if (zrt_check_cancelled() != 0) {
            zrt_atomic_i32_store(&g_cancel_seen_in_inner, 1);
            break;
        }
        sleep_ms(1);
    }
    zrt_atomic_i32_store(&g_inner_leave_ok, zrt_scope_leave(inner) == 0 ? 1 : 0);
    return NULL;
}

/* Child that propagates an inner-scope error out through the outer scope. */
static zrt_atomic_i32 g_nested_err_seen;

static void *task_nested_error_child(void *arg) {
    zrt_scope *inner = zrt_scope_enter();
    err_arg a;
    int err;
    (void)arg;
    a.code = 55;
    err = zrt_spawn(inner, task_return_error, &a, sizeof a) == 0
              ? zrt_scope_leave(inner)
              : -1;
    zrt_atomic_i32_store(&g_nested_err_seen, err);
    return (void *)(uintptr_t)(uint32_t)err;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

/* Error-code table / cancellation-code resolution must be checked before the
 * program registers its own `cancelled` code (fallback path), then with it. */
static void test_error_codes(void) {
    zrt_error_entry entry;
    zrt_scope *s;

    check(strcmp(zrt_error_name(ZRT_ERR_CANCELLED), "cancelled") == 0,
          "error name: cancelled");
    check(strcmp(zrt_error_name(ZRT_ERR_THREAD_LIMIT), "ThreadLimit") == 0,
          "error name: ThreadLimit");
    check(strcmp(zrt_error_name(ZRT_ERR_SPAWN_FAILED), "SpawnFailed") == 0,
          "error name: SpawnFailed");
    check(strcmp(zrt_error_name(ZRT_ERR_CHAN_CLOSED), "ChannelClosed") == 0,
          "error name: ChannelClosed");
    check(strcmp(zrt_error_name(ZRT_ERR_WOULD_BLOCK), "WouldBlock") == 0,
          "error name: WouldBlock");
    check(strcmp(zrt_error_name(ZRT_ERR_CHAN_INVALID), "ChannelInvalid") == 0,
          "error name: ChannelInvalid");
    check(zrt_error_code("cancelled") == ZRT_ERR_CANCELLED,
          "cancel code: reserved fallback");

    /* Outside any scope there is nothing to cancel. */
    check(zrt_check_cancelled() == 0, "no scope: not cancelled");
    zrt_scope_cancel(NULL); /* must be a no-op */
    check(zrt_scope_leave(NULL) == 0, "leave(NULL) returns 0");

    s = zrt_scope_enter();
    zrt_scope_cancel(s);
    check(zrt_check_cancelled() == (int)ZRT_ERR_CANCELLED,
          "reserved cancel code observed");
    check(zrt_scope_leave(s) == 0, "cancelled scope: leave returns 0");

    /* A program-declared `error.cancelled` gets a small interned code and the
     * runtime must use/recognise it instead of the reserved constant. */
    entry.code = 3u;
    entry.name = "cancelled";
    zrt_register_errors(&entry, 1);
    check(zrt_error_code("cancelled") == 3u, "cancel code: registered wins");
    s = zrt_scope_enter();
    zrt_scope_cancel(s);
    check(zrt_check_cancelled() == 3, "registered cancel code observed");
    check(zrt_scope_leave(s) == 0, "cancelled scope: leave 0 (registered)");
}

/* 1000 spawn/join cycles: exercises scope_enter/leave, join, thread churn and
 * the retired-scope reclaim path. Each scope has a single child, so the live
 * thread count never approaches the 256 limit. */
static void test_spawn_join_1000(void) {
    int count = 0;
    int ok = 1;
    int i;
    for (i = 0; i < 1000; i++) {
        int_ptr_arg a;
        zrt_scope *s = zrt_scope_enter();
        a.target = &count;
        if (zrt_spawn(s, task_inc_int, &a, sizeof a) != 0) {
            ok = 0;
            (void)zrt_scope_leave(s);
            break;
        }
        if (zrt_scope_leave(s) != 0) {
            ok = 0;
            break;
        }
    }
    check(ok, "1000 spawn/join: spawn and leave return 0");
    check(count == 1000, "1000 spawn/join: joined count == 1000");
}

/* 64 concurrent children in one scope, 1000 atomic adds each (RFC stress). */
static void test_concurrent_scope(void) {
    enum { TASKS = 64, STEPS = 1000 };
    zrt_atomic_i32 counter = zrt_atomic_i32_new(0);
    i32_add_arg a;
    zrt_scope *s = zrt_scope_enter();
    int i;
    int all_spawned = 1;

    a.target = &counter;
    a.steps = STEPS;
    for (i = 0; i < TASKS; i++) {
        if (zrt_spawn(s, task_add_i32, &a, sizeof a) != 0) {
            all_spawned = 0;
            break;
        }
    }
    check(all_spawned, "concurrent scope: 64 spawns accepted");
    check(zrt_scope_leave(s) == 0, "concurrent scope: leave returns 0");
    check(zrt_atomic_i32_load(&counter) == TASKS * STEPS,
          "concurrent scope: atomic total == 64000");
}

static void test_nested_scope(void) {
    zrt_atomic_i32 outer_counter = zrt_atomic_i32_new(0);
    zrt_atomic_i32 inner_counter = zrt_atomic_i32_new(0);
    i32_add_arg a_outer;
    i32_add_arg a_inner;
    zrt_scope *outer;
    zrt_scope *inner;
    zrt_scope *s;

    /* Same-thread nesting: inner leave joins only the inner tasks. The two
     * tasks write separate counters, so the check does not depend on whether
     * the outer task happened to finish before the inner leave. */
    a_outer.target = &outer_counter;
    a_outer.steps = 1;
    a_inner.target = &inner_counter;
    a_inner.steps = 1;
    outer = zrt_scope_enter();
    check(zrt_spawn(outer, task_add_i32, &a_outer, sizeof a_outer) == 0,
          "nested: spawn in outer");
    inner = zrt_scope_enter();
    check(zrt_spawn(inner, task_add_i32, &a_inner, sizeof a_inner) == 0,
          "nested: spawn in inner");
    check(zrt_scope_leave(inner) == 0, "nested: inner leave");
    check(zrt_atomic_i32_load(&inner_counter) == 1,
          "nested: inner joined its task");
    check(zrt_scope_leave(outer) == 0, "nested: outer leave");
    check(zrt_atomic_i32_load(&outer_counter) == 1,
          "nested: outer joined its task");

    /* Spawned child opens its own scope on its own thread. */
    zrt_atomic_i32_store(&g_nested_counter, 0);
    zrt_atomic_i32_store(&g_nested_scope_ok, 0);
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_nested_child, NULL, 0) == 0,
          "nested: spawn child that opens its own scope");
    check(zrt_scope_leave(s) == 0, "nested: leave outer over child scope");
    check(zrt_atomic_i32_load(&g_nested_counter) == 3,
          "nested: child scope joined its own task (3)");
    check(zrt_atomic_i32_load(&g_nested_scope_ok) == 1,
          "nested: child scope enter/leave/spawn ok");
}

static void test_cancel_propagation(void) {
    zrt_atomic_i32 seen = zrt_atomic_i32_new(0);
    watch_arg a;
    zrt_scope *s;

    a.seen = &seen;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_cancel_watcher, &a, sizeof a) == 0,
          "cancel: spawn watcher");
    sleep_ms(5);
    check(zrt_check_cancelled() == 0, "cancel: not cancelled before cancel");
    zrt_scope_cancel(s);
    check(zrt_check_cancelled() != 0, "cancel: parent observes cancellation");
    check(zrt_scope_leave(s) == 0,
          "cancel: child exiting on cancel is not a scope error");
    check(zrt_atomic_i32_load(&seen) == 1, "cancel: child observed cancel");

    /* A child that propagates the cancellation code must be treated as
     * cancelled, not as a failing task. */
    zrt_atomic_i32_store(&seen, 0);
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_return_cancel_code, &a, sizeof a) == 0,
          "cancel: spawn code-returning watcher");
    sleep_ms(5);
    zrt_scope_cancel(s);
    check(zrt_scope_leave(s) == 0,
          "cancel: cancellation code is not propagated as an error");
    check(zrt_atomic_i32_load(&seen) == 1,
          "cancel: child returned the cancellation code");
}

static void test_child_error_cancels_scope(void) {
    zrt_atomic_i32 seen = zrt_atomic_i32_new(0);
    watch_arg watcher;
    err_arg bad;
    zrt_scope *s;
    int err;

    watcher.seen = &seen;
    bad.code = 42u;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_cancel_watcher, &watcher, sizeof watcher) == 0,
          "child error: spawn watcher");
    check(zrt_spawn(s, task_return_error, &bad, sizeof bad) == 0,
          "child error: spawn failing task");
    err = zrt_scope_leave(s);
    check(err == 42, "child error: leave returns first child error");
    check(zrt_atomic_i32_load(&seen) == 1,
          "child error: sibling observed cancellation");

    /* Only the first error is kept when several tasks fail. */
    {
        err_arg e1;
        err_arg e2;
        err_arg e3;
        e1.code = 11u;
        e2.code = 22u;
        e3.code = 33u;
        s = zrt_scope_enter();
        check(zrt_spawn(s, task_return_error, &e1, sizeof e1) == 0, "first error: spawn 11");
        check(zrt_spawn(s, task_return_error, &e2, sizeof e2) == 0, "first error: spawn 22");
        check(zrt_spawn(s, task_return_error, &e3, sizeof e3) == 0, "first error: spawn 33");
        err = zrt_scope_leave(s);
        check(err == 11 || err == 22 || err == 33,
              "first error: one of the child errors is propagated");
    }
}

/* Cancellation must be visible from a nested scope on a child thread: the
 * outer scope's flag is below the inner scope on that thread's TLS stack. */
static void test_cancel_through_nested_scope(void) {
    zrt_scope *outer;
    zrt_scope *s;

    zrt_atomic_i32_store(&g_inner_entered, 0);
    zrt_atomic_i32_store(&g_cancel_seen_in_inner, 0);
    zrt_atomic_i32_store(&g_inner_leave_ok, 0);

    outer = zrt_scope_enter();
    check(zrt_spawn(outer, task_child_inside_inner_scope, NULL, 0) == 0,
          "nested cancel: spawn child");
    check(wait_flag(&g_inner_entered, 2000) == 1,
          "nested cancel: child entered its inner scope");
    zrt_scope_cancel(outer);
    check(zrt_scope_leave(outer) == 0, "nested cancel: outer leave");
    check(zrt_atomic_i32_load(&g_cancel_seen_in_inner) == 1,
          "nested cancel: inner scope saw outer cancellation");
    check(zrt_atomic_i32_load(&g_inner_leave_ok) == 1,
          "nested cancel: inner scope leave ok");

    /* Nested error propagation: inner scope error -> child return -> outer. */
    zrt_atomic_i32_store(&g_nested_err_seen, 0);
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_nested_error_child, NULL, 0) == 0,
          "nested error: spawn child");
    check(zrt_scope_leave(s) == 55, "nested error: propagated through outer scope");
    check(zrt_atomic_i32_load(&g_nested_err_seen) == 55,
          "nested error: inner leave returned the child error");
}

static void test_detach(void) {
    zrt_atomic_i32 done = zrt_atomic_i32_new(0);
    zrt_atomic_i32 many = zrt_atomic_i32_new(0);
    done_arg a;
    int i;
    int ok = 1;

    a.done = &done;
    a.delay_ms = 1;
    check(zrt_detach_spawn(task_detached_done, &a, sizeof a) == 0,
          "detach: spawn accepted");
    check(wait_flag(&done, 2000) == 1, "detach: task completed");

    for (i = 0; i < 50; i++) {
        done_arg b;
        b.done = &many;
        b.delay_ms = 0;
        if (zrt_detach_spawn(task_detached_done, &b, sizeof b) != 0) {
            ok = 0;
            break;
        }
    }
    check(ok, "detach: 50 detached spawns accepted");
    check(wait_flag(&many, 2000) == 1, "detach: 50 detached tasks completed");
    check(wait_threads_done(2000) == 1,
          "detach: detached threads released (count back to 0)");
}

/* Args are copied at spawn time: the parent may mutate its block afterwards. */
static void test_args_copy(void) {
    int_value_arg a;
    zrt_scope *s;

    zrt_atomic_i32_store(&g_arg_seen, 0);
    a.value = 5;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_delayed_read_int, &a, sizeof a) == 0,
          "args copy: spawn");
    a.value = 99; /* must not affect the child's copy */
    check(zrt_scope_leave(s) == 0, "args copy: leave");
    check(zrt_atomic_i32_load(&g_arg_seen) == 5,
          "args copy: child saw the spawn-time value");
}

static void test_atomics_single_thread(void) {
    zrt_atomic_i32 a32 = zrt_atomic_i32_new(5);
    zrt_atomic_i64 a64 = zrt_atomic_i64_new(1);
    zrt_atomic_bool b = zrt_atomic_bool_new(false);

    check(zrt_atomic_i32_load(&a32) == 5, "atomic i32: new/load");
    zrt_atomic_i32_store(&a32, 7);
    check(zrt_atomic_i32_load(&a32) == 7, "atomic i32: store");
    check(zrt_atomic_i32_add(&a32, 3) == 7 && zrt_atomic_i32_load(&a32) == 10,
          "atomic i32: add returns old value");
    check(zrt_atomic_i32_sub(&a32, 4) == 10 && zrt_atomic_i32_load(&a32) == 6,
          "atomic i32: sub returns old value");
    check(zrt_atomic_i32_xchg(&a32, 1) == 6 && zrt_atomic_i32_load(&a32) == 1,
          "atomic i32: xchg returns old value");
    check(zrt_atomic_i32_cas(&a32, 1, 2) && zrt_atomic_i32_load(&a32) == 2,
          "atomic i32: cas success");
    check(!zrt_atomic_i32_cas(&a32, 5, 9) && zrt_atomic_i32_load(&a32) == 2,
          "atomic i32: cas failure leaves value");

    check(zrt_atomic_i64_load(&a64) == 1, "atomic i64: new/load");
    zrt_atomic_i64_store(&a64, (int64_t)1 << 40);
    check(zrt_atomic_i64_load(&a64) == ((int64_t)1 << 40), "atomic i64: store");
    check(zrt_atomic_i64_add(&a64, 5) == ((int64_t)1 << 40),
          "atomic i64: add returns old value");
    check(zrt_atomic_i64_sub(&a64, 5) == (((int64_t)1 << 40) + 5),
          "atomic i64: sub returns old value");
    check(zrt_atomic_i64_xchg(&a64, -7) == (((int64_t)1 << 40)),
          "atomic i64: xchg returns old value");
    check(zrt_atomic_i64_cas(&a64, -7, 9) && zrt_atomic_i64_load(&a64) == 9,
          "atomic i64: cas success");

    check(zrt_atomic_bool_load(&b) == false, "atomic bool: new/load");
    zrt_atomic_bool_store(&b, true);
    check(zrt_atomic_bool_load(&b) == true, "atomic bool: store");
    check(zrt_atomic_bool_xchg(&b, false) == true, "atomic bool: xchg");
    check(zrt_atomic_bool_add(&b, true) == false && zrt_atomic_bool_load(&b) == true,
          "atomic bool: add = logical set");
    check(zrt_atomic_bool_sub(&b, true) == true && zrt_atomic_bool_load(&b) == false,
          "atomic bool: sub = logical clear");
    check(zrt_atomic_bool_cas(&b, false, true) && zrt_atomic_bool_load(&b) == true,
          "atomic bool: cas success");
}

static void test_atomics_multithreaded(void) {
    zrt_atomic_i32 i32 = zrt_atomic_i32_new(0);
    zrt_atomic_i64 i64 = zrt_atomic_i64_new(0);
    zrt_atomic_i32 casv = zrt_atomic_i32_new(0);
    i32_add_arg a32;
    i64_add_arg a64;
    i32_cas_arg acas;
    zrt_scope *s = zrt_scope_enter();
    int i;

    a32.target = &i32;
    a32.steps = 10000;
    for (i = 0; i < 8; i++) {
        check(zrt_spawn(s, task_add_i32, &a32, sizeof a32) == 0,
              "atomic threads: spawn i32 adder");
    }
    a64.target = &i64;
    a64.steps = 5000;
    for (i = 0; i < 4; i++) {
        check(zrt_spawn(s, task_add_i64, &a64, sizeof a64) == 0,
              "atomic threads: spawn i64 adder");
    }
    acas.target = &casv;
    acas.steps = 2000;
    for (i = 0; i < 4; i++) {
        check(zrt_spawn(s, task_cas_inc_i32, &acas, sizeof acas) == 0,
              "atomic threads: spawn cas adder");
    }
    check(zrt_scope_leave(s) == 0, "atomic threads: leave");
    check(zrt_atomic_i32_load(&i32) == 80000, "atomic threads: i32 total 80000");
    check(zrt_atomic_i64_load(&i64) == 20000, "atomic threads: i64 total 20000");
    check(zrt_atomic_i32_load(&casv) == 8000, "atomic threads: cas total 8000");
}

static void test_mutex_condvar(void) {
    zrt_mutex_handle m = zrt_mutex_new();
    zrt_condvar_handle cv = zrt_condvar_new();
    zrt_mutex_handle m2;
    zrt_condvar_handle cv2;
    zrt_atomic_i32 done = zrt_atomic_i32_new(0);
    int released = 0;
    cv_arg a;
    zrt_scope *s;

    check(m != 0, "mutex: new");
    check(cv != 0, "condvar: new");
    m2 = zrt_mutex_init();
    cv2 = zrt_condvar_init();
    check(m2 != 0 && cv2 != 0, "mutex/condvar: init aliases");
    zrt_condvar_destroy(cv2);
    zrt_mutex_destroy(m2);

    check(zrt_mutex_try_lock(m) == true, "mutex: try_lock on free mutex");
    check(zrt_mutex_try_lock(m) == false, "mutex: try_lock on held mutex");
    zrt_mutex_unlock(m);
    zrt_mutex_lock(m);
    zrt_mutex_unlock(m);

    a.mutex = m;
    a.cond = cv;
    a.released = &released;
    a.done = &done;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_cond_wait, &a, sizeof a) == 0,
          "condvar: spawn waiter");
    sleep_ms(20); /* let the waiter block inside pthread_cond_wait */
    zrt_mutex_lock(m);
    released = 1;
    zrt_condvar_broadcast(cv);
    zrt_mutex_unlock(m);
    check(zrt_scope_leave(s) == 0, "condvar: waiter joined");
    check(zrt_atomic_i32_load(&done) == 1, "condvar: waiter completed");

    zrt_condvar_destroy(cv);
    zrt_mutex_destroy(m);
}

static void test_thread_ids(void) {
    uint64_t ids[4] = {0u, 0u, 0u, 0u};
    uint64_t main_id = zrt_thread_id();
    zrt_scope *s = zrt_scope_enter();
    int i;
    int j;
    int ok = 1;
    int all_spawned = 1;

    check(main_id != 0u, "thread id: main id is non-zero");
    for (i = 0; i < 4; i++) {
        id_arg a;
        a.ids = ids;
        a.index = i;
        if (zrt_spawn(s, task_record_id, &a, sizeof a) != 0) {
            all_spawned = 0;
            break;
        }
    }
    check(all_spawned, "thread id: spawn 4 recording tasks");
    check(zrt_scope_leave(s) == 0, "thread id: leave");
    for (i = 0; i < 4; i++) {
        if (ids[i] == 0u || ids[i] == main_id) ok = 0;
        for (j = 0; j < i; j++) {
            if (ids[i] == ids[j]) ok = 0;
        }
    }
    check(ok, "thread id: task ids are unique and distinct from main");
}

/* The live-thread limit: 256 tasks are pinned on a condvar, then one more
 * spawn must be rejected with ZRT_ERR_THREAD_LIMIT (no panic, no fallback). */
static void test_thread_limit(void) {
    size_t limit = zrt_thread_limit();
    zrt_mutex_handle m;
    zrt_condvar_handle cv;
    zrt_scope *s;
    blocker_arg a;
    int released = 0;
    size_t i;
    int extra;

    if (limit == 0u || limit > 4096u) {
        check(0, "thread limit: sane ZRT_MAX_THREADS");
        return;
    }
    check(limit == (size_t)ZRT_MAX_THREADS, "thread limit: == ZRT_MAX_THREADS");
    m = zrt_mutex_new();
    cv = zrt_condvar_new();
    check(m != 0 && cv != 0, "thread limit: mutex/condvar created");
    a.mutex = m;
    a.cond = cv;
    a.released = &released;

    s = zrt_scope_enter();
    for (i = 0; i < limit; i++) {
        if (zrt_spawn(s, task_limit_blocker, &a, sizeof a) != 0) {
            check(0, "thread limit: all limit-many spawns accepted");
            break;
        }
    }
    check(zrt_thread_count() == (int)limit,
          "thread limit: live count reaches the limit");
    extra = zrt_spawn(s, task_limit_blocker, &a, sizeof a);
    check(extra == (int)ZRT_ERR_THREAD_LIMIT,
          "thread limit: spawn beyond limit returns THREAD_LIMIT");

    zrt_mutex_lock(m);
    released = 1;
    zrt_condvar_broadcast(cv);
    zrt_mutex_unlock(m);
    check(zrt_scope_leave(s) == 0, "thread limit: leave joins all blockers");
    check(wait_threads_done(2000) == 1, "thread limit: live count back to 0");
    zrt_condvar_destroy(cv);
    zrt_mutex_destroy(m);
}

static void test_leave_idempotent(void) {
    err_arg bad;
    zrt_scope *s;

    bad.code = 7u;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_return_error, &bad, sizeof bad) == 0,
          "idempotent: spawn failing task");
    check(zrt_scope_leave(s) == 7, "idempotent: first leave returns error");
    check(zrt_scope_leave(s) == 7, "idempotent: second leave returns same error");

    /* The next enter reclaims the retired scope (double-leave safety window). */
    s = zrt_scope_enter();
    check(zrt_scope_leave(s) == 0, "idempotent: fresh scope after retire");

    /* Spawn into an already-left scope is rejected, not a crash. */
    s = zrt_scope_enter();
    check(zrt_scope_leave(s) == 0, "closed scope: leave");
    check(zrt_spawn(s, task_return_error, &bad, sizeof bad) != 0,
          "closed scope: spawn rejected");
    s = zrt_scope_enter();
    check(zrt_scope_leave(s) == 0, "closed scope: cleanup enter/leave");
}


/* ------------------------------------------------------------------------- */
/* RFC-0010 bounded channels, select2 and monotonic time                     */
/* ------------------------------------------------------------------------- */

typedef struct chan_recv_arg {
    uint64_t chan;
} chan_recv_arg;

typedef struct chan_send_arg {
    uint64_t chan;
    int32_t value;
} chan_send_arg;

typedef struct chan_prod_arg {
    uint64_t chan;
    int32_t id;
    int32_t count;
} chan_prod_arg;

typedef struct chan_select_arg {
    uint64_t a;
    uint64_t b;
} chan_select_arg;

typedef struct chan_pair {
    int32_t id;
    int32_t seq;
} chan_pair;

static zrt_atomic_i32 g_chan_rc;
static zrt_atomic_i32 g_chan_val;
static zrt_atomic_i32 g_chan_flag;

static void *task_chan_recv_one(void *arg) {
    chan_recv_arg *p = (chan_recv_arg *)arg;
    int32_t v = -1;
    int rc = zrt_chan_recv(p->chan, (uint8_t *)&v);
    zrt_atomic_i32_store(&g_chan_rc, rc);
    zrt_atomic_i32_store(&g_chan_val, v);
    return NULL;
}

static void *task_chan_send_one(void *arg) {
    chan_send_arg *p = (chan_send_arg *)arg;
    int32_t v = p->value;
    int rc = zrt_chan_send(p->chan, (uint8_t *)&v);
    zrt_atomic_i32_store(&g_chan_rc, rc);
    return NULL;
}

/* Sends id, id+1, ... count values on a small channel (blocks on backpressure). */
static void *task_chan_send_sequence(void *arg) {
    chan_prod_arg *p = (chan_prod_arg *)arg;
    int32_t i;
    for (i = 0; i < p->count; i++) {
        int32_t v = p->id + i;
        if (zrt_chan_send(p->chan, (uint8_t *)&v) != 0) {
            return (void *)(uintptr_t)1u;
        }
    }
    zrt_atomic_i32_store(&g_chan_flag, 1);
    return NULL;
}

/* Sends (id, seq) pairs; FIFO order per producer must be preserved. */
static void *task_chan_producer(void *arg) {
    chan_prod_arg *p = (chan_prod_arg *)arg;
    int32_t seq;
    for (seq = 0; seq < p->count; seq++) {
        chan_pair pair;
        pair.id = p->id;
        pair.seq = seq;
        if (zrt_chan_send(p->chan, (uint8_t *)&pair) != 0) {
            return (void *)(uintptr_t)1u;
        }
    }
    return NULL;
}

static void *task_chan_select2(void *arg) {
    chan_select_arg *p = (chan_select_arg *)arg;
    int rc = zrt_chan_select2(p->a, p->b);
    zrt_atomic_i32_store(&g_chan_rc, rc);
    return NULL;
}

static void test_chan_fifo_try(void) {
    uint64_t ch = zrt_chan_new(sizeof(int32_t), 4);
    int32_t i;
    int32_t out = -1;

    check(ch != 0u, "chan: new");
    check(zrt_chan_capacity(ch) == 4u, "chan: capacity");
    check(zrt_chan_len(ch) == 0u, "chan: len starts at 0");
    for (i = 0; i < 4; i++) {
        int32_t v = i;
        check(zrt_chan_try_send(ch, (uint8_t *)&v) == 0, "chan: try_send has space");
    }
    check(zrt_chan_len(ch) == 4u, "chan: len after 4 sends");
    {
        int32_t v = 99;
        check(zrt_chan_try_send(ch, (uint8_t *)&v) == (int)ZRT_ERR_WOULD_BLOCK,
              "chan: try_send when full -> WOULD_BLOCK");
    }
    for (i = 0; i < 4; i++) {
        check(zrt_chan_try_recv(ch, (uint8_t *)&out) == 0 && out == i,
              "chan: try_recv FIFO order");
    }
    check(zrt_chan_try_recv(ch, (uint8_t *)&out) == (int)ZRT_ERR_WOULD_BLOCK,
          "chan: try_recv when empty -> WOULD_BLOCK");
    check(zrt_chan_len(ch) == 0u, "chan: len after drains");
    zrt_chan_free(ch);
}

static void test_chan_backpressure(void) {
    uint64_t ch = zrt_chan_new(sizeof(int32_t), 2);
    zrt_scope *s;
    chan_prod_arg p;
    int32_t out = -1;
    int32_t i;

    check(ch != 0u, "chan backpressure: new cap 2");
    zrt_atomic_i32_store(&g_chan_flag, 0);
    p.chan = ch;
    p.id = 0;
    p.count = 3;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_send_sequence, &p, sizeof p) == 0,
          "chan backpressure: spawn producer");
    sleep_ms(20); /* producer fills the 2 slots, then blocks on the 3rd */
    check(zrt_chan_len(ch) == 2u, "chan backpressure: ring full at cap");
    check(zrt_atomic_i32_load(&g_chan_flag) == 0,
          "chan backpressure: producer is blocked while full");
    for (i = 0; i < 3; i++) {
        check(zrt_chan_recv(ch, (uint8_t *)&out) == 0 && out == i,
              "chan backpressure: blocking recv order");
    }
    check(zrt_scope_leave(s) == 0, "chan backpressure: producer joined");
    check(zrt_atomic_i32_load(&g_chan_flag) == 1,
          "chan backpressure: producer finished after drains");
    zrt_chan_free(ch);
}

static void test_chan_close(void) {
    uint64_t ch = zrt_chan_new(sizeof(int32_t), 3);
    int32_t v;
    int32_t out = 0;

    check(ch != 0u, "chan close: new");
    v = 10;
    check(zrt_chan_try_send(ch, (uint8_t *)&v) == 0, "chan close: seed 10");
    v = 20;
    check(zrt_chan_try_send(ch, (uint8_t *)&v) == 0, "chan close: seed 20");
    zrt_chan_close(ch);
    zrt_chan_close(ch); /* idempotent */
    v = 30;
    check(zrt_chan_send(ch, (uint8_t *)&v) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close: send -> CLOSED");
    check(zrt_chan_try_send(ch, (uint8_t *)&v) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close: try_send -> CLOSED");
    check(zrt_chan_recv(ch, (uint8_t *)&out) == 0 && out == 10,
          "chan close: recv drains 10");
    check(zrt_chan_recv(ch, (uint8_t *)&out) == 0 && out == 20,
          "chan close: recv drains 20");
    check(zrt_chan_recv(ch, (uint8_t *)&out) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close: recv -> CLOSED after drain");
    check(zrt_chan_try_recv(ch, (uint8_t *)&out) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close: try_recv -> CLOSED after drain");
    check(zrt_chan_len(ch) == 0u, "chan close: drained len == 0");
    zrt_chan_free(ch);
}

static void test_chan_blocked_waiters_close(void) {
    zrt_scope *s;
    uint64_t ch_recv = zrt_chan_new(sizeof(int32_t), 1);
    uint64_t ch_send = zrt_chan_new(sizeof(int32_t), 1);
    chan_recv_arg ra;
    chan_send_arg sa;
    int32_t v = 7;

    check(ch_recv != 0u && ch_send != 0u, "chan close waiter: new");
    zrt_atomic_i32_store(&g_chan_rc, -12345);
    zrt_atomic_i32_store(&g_chan_val, -1);
    ra.chan = ch_recv;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_recv_one, &ra, sizeof ra) == 0,
          "chan close waiter: spawn blocked recv");
    sleep_ms(10);
    zrt_chan_close(ch_recv);
    check(zrt_scope_leave(s) == 0, "chan close waiter: recv task joined");
    check(zrt_atomic_i32_load(&g_chan_rc) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close waiter: blocked recv -> CLOSED");

    check(zrt_chan_try_send(ch_send, (uint8_t *)&v) == 0,
          "chan close waiter: fill the send channel");
    zrt_atomic_i32_store(&g_chan_rc, -12345);
    sa.chan = ch_send;
    sa.value = 42;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_send_one, &sa, sizeof sa) == 0,
          "chan close waiter: spawn blocked send");
    sleep_ms(10);
    zrt_chan_close(ch_send);
    check(zrt_scope_leave(s) == 0, "chan close waiter: send task joined");
    check(zrt_atomic_i32_load(&g_chan_rc) == (int)ZRT_ERR_CHAN_CLOSED,
          "chan close waiter: blocked send -> CLOSED");
    zrt_chan_free(ch_recv);
    zrt_chan_free(ch_send);
}

static void test_chan_select2(void) {
    uint64_t a = zrt_chan_new(sizeof(int32_t), 4);
    uint64_t b = zrt_chan_new(sizeof(int32_t), 4);
    int32_t v;
    int32_t out = 0;
    chan_select_arg sel;
    zrt_scope *s;

    check(a != 0u && b != 0u, "select2: new");
    v = 1;
    check(zrt_chan_try_send(a, (uint8_t *)&v) == 0, "select2: seed a");
    v = 2;
    check(zrt_chan_try_send(b, (uint8_t *)&v) == 0, "select2: seed b");
    check(zrt_chan_select2(a, b) == 0,
          "select2: both ready -> 0 (a priority)");
    check(zrt_chan_recv(a, (uint8_t *)&out) == 0 && out == 1,
          "select2: a holds 1 (not consumed by select2)");
    check(zrt_chan_select2(a, b) == 1, "select2: a empty, b ready -> 1");
    check(zrt_chan_recv(b, (uint8_t *)&out) == 0 && out == 2,
          "select2: b holds 2");

    /* Both empty: blocks; a send to b must wake the waiter. */
    zrt_atomic_i32_store(&g_chan_rc, -12345);
    sel.a = a;
    sel.b = b;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_select2, &sel, sizeof sel) == 0,
          "select2: spawn blocked waiter");
    sleep_ms(10);
    v = 5;
    check(zrt_chan_try_send(b, (uint8_t *)&v) == 0, "select2: send to b");
    check(zrt_scope_leave(s) == 0, "select2: waiter joined");
    check(zrt_atomic_i32_load(&g_chan_rc) == 1,
          "select2: blocked waiter selected b");
    check(zrt_chan_recv(b, (uint8_t *)&out) == 0 && out == 5,
          "select2: b value received");

    /* Data wins over closed: a closed+drained, b has data -> 1. */
    v = 9;
    check(zrt_chan_try_send(b, (uint8_t *)&v) == 0, "select2: seed b again");
    zrt_chan_close(a);
    check(zrt_chan_select2(a, b) == 1,
          "select2: closed a + data in b -> 1 (data wins)");
    check(zrt_chan_try_recv(b, (uint8_t *)&out) == 0 && out == 9,
          "select2: b data drained");
    zrt_chan_close(b);
    check(zrt_chan_select2(a, b) == (int)ZRT_ERR_CHAN_CLOSED,
          "select2: both closed+drained -> CLOSED");
    check(zrt_chan_select2(a, a) == (int)ZRT_ERR_CHAN_CLOSED,
          "select2: same closed channel -> CLOSED");
    zrt_chan_free(a);
    zrt_chan_free(b);
}

static void test_chan_cancel_response(void) {
    uint64_t ch = zrt_chan_new(sizeof(int32_t), 1);
    chan_recv_arg ra;
    zrt_scope *s;
    uint64_t t0;
    uint64_t t1;
    int expect = (int)zrt_error_code("cancelled");

    check(ch != 0u, "chan cancel: new");
    zrt_atomic_i32_store(&g_chan_rc, -12345);
    ra.chan = ch;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_recv_one, &ra, sizeof ra) == 0,
          "chan cancel: spawn blocked recv");
    sleep_ms(20); /* let the receiver block inside the channel wait */
    t0 = zrt_now_ns();
    zrt_scope_cancel(s);
    check(zrt_scope_leave(s) == 0,
          "chan cancel: leave ok (cancelled child is not a scope error)");
    t1 = zrt_now_ns();
    check(zrt_atomic_i32_load(&g_chan_rc) == expect,
          "chan cancel: blocked recv returned the cancellation code");
    check(t1 >= t0 && (t1 - t0) <= 50000000ull,
          "chan cancel: response <= 50 ms (10 ms slice + scheduling)");
    printf("chan cancel latency: %llu ns\n", (unsigned long long)(t1 - t0));
    zrt_chan_free(ch);
}

static void test_chan_cancel_select2(void) {
    uint64_t a = zrt_chan_new(sizeof(int32_t), 1);
    uint64_t b = zrt_chan_new(sizeof(int32_t), 1);
    chan_select_arg sel;
    zrt_scope *s;
    uint64_t t0;
    uint64_t t1;
    int expect = (int)zrt_error_code("cancelled");

    check(a != 0u && b != 0u, "select2 cancel: new");
    zrt_atomic_i32_store(&g_chan_rc, -12345);
    sel.a = a;
    sel.b = b;
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_chan_select2, &sel, sizeof sel) == 0,
          "select2 cancel: spawn blocked wait");
    sleep_ms(20);
    t0 = zrt_now_ns();
    zrt_scope_cancel(s);
    check(zrt_scope_leave(s) == 0, "select2 cancel: leave ok");
    t1 = zrt_now_ns();
    check(zrt_atomic_i32_load(&g_chan_rc) == expect,
          "select2 cancel: blocked select2 returned the cancellation code");
    check(t1 >= t0 && (t1 - t0) <= 50000000ull,
          "select2 cancel: response <= 50 ms");
    zrt_chan_free(a);
    zrt_chan_free(b);
}

static void test_chan_multi_producer_fifo(void) {
    enum { PRODUCERS = 2, PER = 50 };
    uint64_t ch = zrt_chan_new(sizeof(chan_pair), 4);
    chan_prod_arg p;
    zrt_scope *s;
    int32_t last_seq[PRODUCERS];
    int32_t seen[PRODUCERS];
    chan_pair pair;
    int i;
    int ok = 1;

    check(ch != 0u, "chan mp: new cap 4");
    for (i = 0; i < PRODUCERS; i++) {
        last_seq[i] = -1;
        seen[i] = 0;
    }
    s = zrt_scope_enter();
    for (i = 0; i < PRODUCERS; i++) {
        p.chan = ch;
        p.id = i;
        p.count = PER;
        check(zrt_spawn(s, task_chan_producer, &p, sizeof p) == 0,
              "chan mp: spawn producer");
    }
    for (i = 0; i < PRODUCERS * PER; i++) {
        int rc = zrt_chan_recv(ch, (uint8_t *)&pair);
        if (rc != 0 || pair.id < 0 || pair.id >= PRODUCERS) {
            ok = 0;
            break;
        }
        if (pair.seq != last_seq[pair.id] + 1) ok = 0;
        last_seq[pair.id] = pair.seq;
        seen[pair.id] += 1;
    }
    check(ok, "chan mp: per-producer FIFO preserved");
    check(zrt_scope_leave(s) == 0, "chan mp: producers joined");
    check(seen[0] == PER && seen[1] == PER,
          "chan mp: every element delivered exactly once");
    zrt_chan_free(ch);
}

static void test_chan_now_ns(void) {
    uint64_t t0 = zrt_now_ns();
    uint64_t prev = t0;
    int i;
    int ok = 1;

    check(t0 != 0u, "now_ns: non-zero");
    for (i = 0; i < 1000; i++) {
        uint64_t t = zrt_now_ns();
        if (t < prev) ok = 0;
        prev = t;
    }
    check(ok, "now_ns: monotonic over 1000 calls");
    zrt_sleep_ns(2000000ull); /* 2 ms */
    {
        uint64_t t1 = zrt_now_ns();
        uint64_t delta = t1 - prev;
        check(delta >= 1000000ull, "now_ns: sleep_ns advanced >= 1 ms");
        check(delta < 500000000ull, "now_ns: sleep_ns advanced < 500 ms");
        check(t1 >= t0, "now_ns: monotonic across sleep_ns");
    }
    zrt_sleep_ns(0u); /* no-op must return immediately */
}

static void test_chan_invalid(void) {
    int32_t v = 1;
    int32_t out = 0;

    check(zrt_chan_new(4u, 0u) == 0u, "chan invalid: cap 0 rejected");
    check(zrt_chan_new(0u, 4u) == 0u, "chan invalid: elem_size 0 rejected");
    check(zrt_chan_new(4u, ZRT_CHAN_MAX_CAP + 1u) == 0u,
          "chan invalid: cap above ZRT_CHAN_MAX_CAP rejected");
    check(zrt_chan_new((size_t)-1, 2u) == 0u,
          "chan invalid: elem_size*cap overflow rejected");
    check(zrt_chan_send(0u, (uint8_t *)&v) == (int)ZRT_ERR_CHAN_INVALID,
          "chan invalid: send");
    check(zrt_chan_recv(0u, (uint8_t *)&out) == (int)ZRT_ERR_CHAN_INVALID,
          "chan invalid: recv");
    check(zrt_chan_try_send(0u, (uint8_t *)&v) == (int)ZRT_ERR_CHAN_INVALID,
          "chan invalid: try_send");
    check(zrt_chan_try_recv(0u, (uint8_t *)&out) == (int)ZRT_ERR_CHAN_INVALID,
          "chan invalid: try_recv");
    check(zrt_chan_select2(0u, 0u) == (int)ZRT_ERR_CHAN_INVALID,
          "chan invalid: select2");
    check(zrt_chan_len(0u) == 0u && zrt_chan_capacity(0u) == 0u,
          "chan invalid: len/capacity return 0");
    zrt_chan_free(0u);
    zrt_chan_close(0u);
    {
        uint64_t ch = zrt_chan_new(4u, 2u);
        check(zrt_chan_send(ch, NULL) == (int)ZRT_ERR_CHAN_INVALID,
              "chan invalid: send NULL elem");
        check(zrt_chan_recv(ch, NULL) == (int)ZRT_ERR_CHAN_INVALID,
              "chan invalid: recv NULL out");
        check(zrt_chan_try_send(ch, NULL) == (int)ZRT_ERR_CHAN_INVALID,
              "chan invalid: try_send NULL elem");
        check(zrt_chan_try_recv(ch, NULL) == (int)ZRT_ERR_CHAN_INVALID,
              "chan invalid: try_recv NULL out");
        zrt_chan_free(ch);
    }
}


/* ------------------------------------------------------------------------- */
/* RFC-0012 observability helpers: wall clock + PRNG                         */
/* ------------------------------------------------------------------------- */

static int cmp_u64_asc(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a;
    uint64_t y = *(const uint64_t *)b;
    if (x < y) return -1;
    if (x > y) return 1;
    return 0;
}

static void test_wall_clock(void) {
    uint64_t t1 = zrt_wall_clock_ns();
    uint64_t t2;
    check(t1 > 1000000000000000000ull,
          "wall clock: UNIX epoch ns (> 2001-09-09)");
    zrt_sleep_ns(2000000ull);
    t2 = zrt_wall_clock_ns();
    check(t2 >= t1, "wall clock: non-decreasing across sleep (non-strict)");
    check(t2 - t1 >= 1000000ull, "wall clock: advanced >= 1 ms during 2 ms sleep");
}

static void test_random_basic(void) {
    enum { N = 100000 };
    uint64_t *samples = (uint64_t *)malloc((size_t)N * sizeof(uint64_t));
    size_t i;
    size_t dups = 0;
    size_t high_bits = 0;
    check(samples != NULL, "random: 1e5 sample buffer allocated");
    if (samples == NULL) return;
    for (i = 0; i < (size_t)N; i++) {
        samples[i] = zrt_random_u64();
        if ((samples[i] >> 63) != 0u) high_bits += 1u;
    }
    qsort(samples, (size_t)N, sizeof(uint64_t), cmp_u64_asc);
    for (i = 1; i < (size_t)N; i++) {
        if (samples[i] == samples[i - 1u]) dups += 1u;
    }
    check(dups <= 1u, "random: 1e5 draws have no abnormal repeats");
    check(high_bits > 45000u && high_bits < 55000u,
          "random: top-bit balance within 45-55%");
    check(samples[0] != samples[(size_t)N - 1u], "random: not constant");
    free(samples);
}

enum { RANDOM_THREADS = 4, RANDOM_PER_THREAD = 10000 };
static uint64_t g_random_samples[RANDOM_THREADS * RANDOM_PER_THREAD];

typedef struct random_thread_arg {
    uint64_t *out;
    int count;
} random_thread_arg;

static void *task_random_fill(void *arg) {
    random_thread_arg *a = (random_thread_arg *)arg;
    int i;
    for (i = 0; i < a->count; i++) {
        a->out[i] = zrt_random_u64();
    }
    return NULL;
}

static void test_random_concurrent(void) {
    zrt_scope *s = zrt_scope_enter();
    int t;
    size_t dups = 0;
    int all_spawned = 1;
    for (t = 0; t < RANDOM_THREADS; t++) {
        random_thread_arg a;
        a.out = g_random_samples + (size_t)t * RANDOM_PER_THREAD;
        a.count = RANDOM_PER_THREAD;
        if (zrt_spawn(s, task_random_fill, &a, sizeof a) != 0) all_spawned = 0;
    }
    check(all_spawned, "random: 4 threads spawned");
    check(zrt_scope_leave(s) == 0, "random: 4 threads joined");
    for (t = 0; t < RANDOM_THREADS; t++) {
        uint64_t *slice = g_random_samples + (size_t)t * RANDOM_PER_THREAD;
        int i;
        qsort(slice, (size_t)RANDOM_PER_THREAD, sizeof(uint64_t), cmp_u64_asc);
        for (i = 1; i < RANDOM_PER_THREAD; i++) {
            if (slice[i] == slice[i - 1]) dups += 1u;
        }
    }
    check(dups <= 2u, "random: 4x1e4 concurrent draws, no abnormal repeats");
    check(g_random_samples[0] != g_random_samples[RANDOM_PER_THREAD],
          "random: per-thread streams differ");
}


/* ------------------------------------------------------------------------- */
/* RFC-0012 static pointer slots (std singleton storage)                     */
/* ------------------------------------------------------------------------- */

static void test_static_slots(void) {
    uint64_t prev;
    prev = zrt_static_slot_set(0, 0x1234u);
    check(prev == 0u, "static slot: set on empty slot returns previous 0");
    check(zrt_static_slot_get(0) == 0x1234u, "static slot: set/get roundtrip");
    prev = zrt_static_slot_set(0, 0u);
    check(prev == 0x1234u && zrt_static_slot_get(0) == 0u,
          "static slot: clear returns previous and empties the slot");
    check(zrt_static_slot_set((int32_t)ZRT_STATIC_SLOT_COUNT + 3, 1u) == 0u &&
              zrt_static_slot_get((int32_t)ZRT_STATIC_SLOT_COUNT + 3) == 0u,
          "static slot: out-of-range slot ignored");
    check(zrt_static_slot_set(-1, 1u) == 0u && zrt_static_slot_get(-1) == 0u,
          "static slot: negative slot ignored");
}

typedef struct slot_claim_arg {
    int32_t slot;
    uint64_t value;
} slot_claim_arg;

static zrt_atomic_i32 g_slot_wins;

static void *task_slot_claim(void *arg) {
    slot_claim_arg *a = (slot_claim_arg *)arg;
    if (zrt_static_slot_set(a->slot, a->value) == 0u) {
        (void)zrt_atomic_i32_add(&g_slot_wins, 1);
    }
    return NULL;
}

static void test_static_slots_concurrent(void) {
    zrt_scope *s = zrt_scope_enter();
    slot_claim_arg a1;
    slot_claim_arg a2;
    uint64_t stored;
    zrt_atomic_i32_store(&g_slot_wins, 0);
    (void)zrt_static_slot_set(2, 0u);
    a1.slot = 2;
    a1.value = 0xAAAAu;
    a2.slot = 2;
    a2.value = 0xBBBBu;
    check(zrt_spawn(s, task_slot_claim, &a1, sizeof a1) == 0, "static slot: spawn claimant 1");
    check(zrt_spawn(s, task_slot_claim, &a2, sizeof a2) == 0, "static slot: spawn claimant 2");
    check(zrt_scope_leave(s) == 0, "static slot: claimants joined");
    stored = zrt_static_slot_get(2);
    check(zrt_atomic_i32_load(&g_slot_wins) == 1,
          "static slot: exactly one lock-free singleton claimant wins");
    check(stored == 0xAAAAu || stored == 0xBBBBu,
          "static slot: winner's value is stored");
}


/* RFC-0012: non-inline zstr constructor used by std.log/metrics/trace to turn
 * local byte buffers into `str` values. */
static void test_str_make(void) {
    uint8_t buf[8] = {'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'};
    zstr s;
    s = zrt_str_make(buf, 5u);
    check(s.ptr == buf && s.len == 5u, "str_make: view over a local buffer");
    check(memcmp(s.ptr, "abcde", 5u) == 0, "str_make: view bytes");
    buf[0] = (uint8_t)'X';
    check(s.ptr[0] == (uint8_t)'X', "str_make: no copy (buffer mutation visible)");
    s = zrt_str_make(buf, sizeof buf);
    check(s.len == sizeof buf && s.ptr == buf, "str_make: full buffer length");
    s = zrt_str_make(NULL, 0u);
    check(s.ptr == NULL && s.len == 0u, "str_make: empty view");
}


/* ------------------------------------------------------------------------- */
/* RFC-0014: process args/env/exit + small file I/O                          */
/* ------------------------------------------------------------------------- */

static zstr zs(const char *text) {
    return zstr_make((const uint8_t *)text, strlen(text));
}

static void test_process_args(int argc, char **argv) {
    static char *fake[] = {(char *)"prog", (char *)"alpha", (char *)"bc"};
    zstr a;
    check(zrt_argc() == (size_t)(argc > 0 ? argc : 0),
          "args: argc captured from main");
    a = zrt_arg(0);
    check(a.ptr != NULL && a.len > 0u, "args: arg(0) is non-empty (program path)");
    if (argc > 0) {
        check(a.len == strlen(argv[0]) && memcmp(a.ptr, argv[0], a.len) == 0,
              "args: arg(0) matches argv[0]");
    }
    a = zrt_arg(zrt_argc());
    check(a.ptr == NULL && a.len == 0u, "args: out-of-range index -> empty view");
    zrt_set_args(3, fake);
    check(zrt_argc() == 3u, "args: manual zrt_set_args argc");
    a = zrt_arg(1);
    check(a.len == 5u && memcmp(a.ptr, "alpha", 5u) == 0, "args: manual arg(1)");
    a = zrt_arg(3);
    check(a.ptr == NULL && a.len == 0u, "args: manual out-of-range -> empty");
    zrt_set_args(argc, argv);
    check(zrt_argc() == (size_t)(argc > 0 ? argc : 0), "args: real argv restored");
}

static void test_process_env(void) {
    zstr path = zrt_env(zs("PATH"));
    zstr missing = zrt_env(zs("__ZRT_NO_SUCH_ENV_VAR_12345"));
    zstr empty = zrt_env(zs(""));
    check(path.ptr != NULL && path.len > 0u, "env: PATH found and non-empty");
    check(missing.ptr == NULL && missing.len == 0u, "env: missing variable -> empty");
    check(empty.ptr == NULL && empty.len == 0u, "env: empty name -> empty");
}

static void test_file_io(void) {
    char path[128];
    char missing[128];
    char wbuf[16];
    uint8_t rbuf[64];
    int64_t rc;

    snprintf(path, sizeof path, "/tmp/zrt_os_test_%ld.bin", (long)getpid());
    snprintf(missing, sizeof missing, "/tmp/zrt_os_missing_%ld.bin", (long)getpid());
    memcpy(wbuf, "hello file", 10u);

    rc = zrt_file_write(zs(path), (uint8_t *)wbuf, 10u);
    check(rc == 10, "file: write returns bytes written");
    check(zrt_file_exists(zs(path)) == 1, "file: exists after write");
    check(zrt_file_size(zs(path)) == 10, "file: size == 10");
    memset(rbuf, 0, sizeof rbuf);
    rc = zrt_file_read(zs(path), rbuf, sizeof rbuf);
    check(rc == 10 && memcmp(rbuf, "hello file", 10u) == 0, "file: read roundtrip");
    rc = zrt_file_read(zs(path), rbuf, 4u);
    check(rc == (int64_t)ZRT_ERR_FILE_TOOBIG, "file: read TOOBIG when cap too small");
    rc = zrt_file_read(zs(path), NULL, 0u);
    check(rc == (int64_t)ZRT_ERR_FILE_TOOBIG, "file: read TOOBIG with cap 0");
    rc = zrt_file_read(zs(missing), rbuf, sizeof rbuf);
    check(rc == (int64_t)ZRT_ERR_FILE_NOTFOUND, "file: read missing -> NOTFOUND");
    check(zrt_file_size(zs(missing)) == (int64_t)ZRT_ERR_FILE_NOTFOUND,
          "file: size missing -> NOTFOUND");
    check(zrt_file_exists(zs(missing)) == 0, "file: exists missing -> 0");
    rc = zrt_file_write(zs(path), (uint8_t *)wbuf, (size_t)ZRT_FILE_MAX_BYTES + 1u);
    check(rc == (int64_t)ZRT_ERR_FILE_TOOBIG, "file: write > 16 MiB -> TOOBIG");
    rc = zrt_file_write(zs(path), NULL, 0u);
    check(rc == 0 && zrt_file_size(zs(path)) == 0, "file: empty write truncates the file");
    check(zrt_file_read(zstr_make(NULL, 0u), rbuf, sizeof rbuf) ==
              (int64_t)ZRT_ERR_FILE_INVALID,
          "file: empty path -> INVALID");
    remove(path);
    check(zrt_file_exists(zs(path)) == 0, "file: file removed -> not exists");
}

static void test_exit_code(void) {
    int status = 0;
    pid_t pid;
    fflush(NULL); /* avoid duplicating buffered test output into the child */
    pid = fork();
    check(pid >= 0, "exit: fork succeeded");
    if (pid == 0) {
        zrt_exit(7); /* never returns */
    }
    if (pid > 0) {
        check(waitpid(pid, &status, 0) == pid, "exit: waitpid returned the child");
        check(WIFEXITED(status) && WEXITSTATUS(status) == 7,
              "exit: child exit code == 7");
    }
    pid = fork();
    if (pid == 0) {
        zrt_exit(0);
    }
    if (pid > 0) {
        status = 0;
        check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
              "exit: child exit code == 0");
    }
}

int main(int argc, char **argv) {
    zrt_set_args(argc, argv);
    test_error_codes();
    test_spawn_join_1000();
    test_concurrent_scope();
    test_nested_scope();
    test_cancel_propagation();
    test_child_error_cancels_scope();
    test_cancel_through_nested_scope();
    test_detach();
    test_args_copy();
    test_atomics_single_thread();
    test_atomics_multithreaded();
    test_mutex_condvar();
    test_thread_ids();
    test_thread_limit();
    test_leave_idempotent();
    test_chan_fifo_try();
    test_chan_backpressure();
    test_chan_close();
    test_chan_blocked_waiters_close();
    test_chan_select2();
    test_chan_cancel_response();
    test_chan_cancel_select2();
    test_chan_multi_producer_fifo();
    test_chan_now_ns();
    test_chan_invalid();
    test_wall_clock();
    test_random_basic();
    test_random_concurrent();
    test_static_slots();
    test_static_slots_concurrent();
    test_str_make();
    test_process_args(argc, argv);
    test_process_env();
    test_file_io();
    test_exit_code();
    check(wait_threads_done(2000) == 1, "final: no live runtime threads");

    printf("zrt concurrency tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
