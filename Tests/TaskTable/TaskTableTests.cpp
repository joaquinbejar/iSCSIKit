// Host tests for Dext/TaskTable.h: named cases, then every interleaving of a
// small model. No driver, no clock, no threads.
#include "../../Dext/TargetTable.h"
#include "../../Dext/TaskTable.h"
#include "../../Dext/TransferLimits.h"

#include <cstdio>
#include <cstdlib>
#include <set>
#include <string>
#include <vector>

using namespace iscsikit;

static std::string trail;  // events leading to the current model state

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            std::printf("FAIL %s:%d: %s\n  after: %s\n", __FILE__, __LINE__, #cond, \
                        trail.c_str());                                          \
            std::exit(1);                                                        \
        }                                                                        \
    } while (0)

struct Payload {
    int completions = 0;
};
using Table = TaskTable<Payload, 64>;
using Slot = Table::Slot;

struct Fixture {
    Table t;
    uint64_t epoch = t.connect();
    uint64_t seq = 0;

    uint64_t admit(uint64_t target, uint64_t id, uint64_t deadline = 100)
    {
        Slot * s = nullptr;
        CHECK(t.admit(target, id, ++seq, 0, deadline, &s) == AdmitResult::admitted && s);
        return seq;
    }
    uint64_t pending(uint64_t target, uint64_t id, uint64_t deadline = 100)
    {
        uint64_t s = admit(target, id, deadline);
        CHECK(!t.publish(s));
        return s;
    }
    uint64_t inFlight(uint64_t target, uint64_t id, uint64_t deadline = 100)
    {
        uint64_t s = pending(target, id, deadline);
        CHECK(t.beginDequeue(epoch, id, s));
        CHECK(!t.endDequeue(s, true));
        return s;
    }
    uint32_t used() const
    {
        uint32_t n = 0;
        for (uint32_t i = 0; i < Table::capacity(); i++) {
            n += t.at(i).state != TaskState::free_;
        }
        return n;
    }
};

static void normalAndDuplicateResponse()
{
    Fixture f;
    uint64_t s = f.inFlight(1, 7);
    Slot * done = f.t.respond(f.epoch, 1, 7, s);
    CHECK(done && done->reason == EndReason::response);
    CHECK(!f.t.respond(f.epoch, 1, 7, s));  // while completing
    f.t.finish(done);
    CHECK(!f.t.respond(f.epoch, 1, 7, s));  // after
    CHECK(f.used() == 0);
}

static void staleResponseAfterIdReuse()
{
    Fixture f;
    uint64_t old = f.inFlight(1, 64, 10);
    f.t.finish(f.t.takeExpired(10));
    uint64_t fresh = f.inFlight(1, 64);
    CHECK(!f.t.respond(f.epoch, 1, 64, old));
    CHECK(f.t.respond(f.epoch, 1, 64, fresh));
}

static void foreignResponse()
{
    Fixture f;
    uint64_t s = f.inFlight(1, 7);
    CHECK(!f.t.respond(f.epoch, 2, 7, s));
    CHECK(!f.t.respond(f.epoch + 1, 1, 7, s));
    CHECK(!f.t.respond(f.epoch, 1, 8, s));
    CHECK(f.t.respond(f.epoch, 1, 7, s));
}

static void deadlineAndResponseInBothOrders()
{
    Fixture f;
    uint64_t a = f.inFlight(1, 1);
    CHECK(!f.t.takeExpired(99));
    Slot * s = f.t.takeExpired(100);
    CHECK(s && s->reason == EndReason::deadline);
    CHECK(!f.t.respond(f.epoch, 1, 1, a));
    f.t.finish(s);
    uint64_t b = f.inFlight(1, 1);
    s = f.t.respond(f.epoch, 1, 1, b);
    CHECK(s && !f.t.takeExpired(1000));
}

static void lostNotification()
{
    Fixture f;
    f.pending(1, 7, 50);
    CHECK(f.t.nextDeadline() == 50);
    CHECK(f.t.takeExpired(50));
    CHECK(f.t.nextDeadline() == kNoDeadline);
}

static void endedWhileAdmitting()
{
    Fixture f;
    uint64_t s = f.admit(1, 7, 10);
    CHECK(!f.t.takeExpired(10));  // UserProcessParallelTask has not returned
    CHECK(!f.t.takeAborted(1, 7));
    CHECK(!f.t.beginDequeue(f.epoch, 7, s));
    Slot * mine = f.t.publish(s);
    CHECK(mine && mine->reason == EndReason::deadline);  // the first reason
}

static void failedByTheDext()
{
    Fixture f;
    uint64_t s = f.admit(1, 7);
    CHECK(!f.t.fail(s));  // still admitting: latched
    Slot * mine = f.t.publish(s);
    CHECK(mine && mine->reason == EndReason::failed);
    s = f.pending(1, 8);
    mine = f.t.fail(s);
    CHECK(mine && mine->seq == s && !f.t.fail(s));
}

// Only an expired task the daemon really holds can still reach the disk.
static void deliveredFlag()
{
    Fixture f;
    f.pending(1, 7, 10);
    Slot * s = f.t.takeExpired(10);
    CHECK(s && !s->delivered);
    f.inFlight(1, 8, 10);
    s = f.t.takeExpired(10);
    CHECK(s && s->delivered);
    uint64_t late = f.pending(1, 9, 10);
    CHECK(f.t.beginDequeue(f.epoch, 9, late));
    CHECK(!f.t.takeExpired(10));
    s = f.t.endDequeue(late, true);  // the caller must not hand it over
    CHECK(s && !s->delivered);
}

static void zeroedMemoryIsAnEmptyTable()
{
    alignas(Table) static unsigned char raw[sizeof(Table)];
    Table & t = *reinterpret_cast<Table *>(raw);
    CHECK(!t.active() && !t.connected() && t.nextDeadline() == kNoDeadline);
    CHECK(!t.takeExpired(UINT64_MAX - 1) && !t.takeOrphan());
    CHECK(t.connect() == 1);
}

static void disconnectInEveryState()
{
    Fixture f;
    uint64_t admitting = f.admit(1, 1);
    f.pending(1, 2);
    uint64_t dequeuing = f.pending(1, 3);
    CHECK(f.t.beginDequeue(f.epoch, 3, dequeuing));
    f.inFlight(1, 4);
    Slot * completing = f.t.respond(f.epoch, 1, 5, f.inFlight(1, 5));
    CHECK(completing);

    f.t.disconnect(f.epoch);
    f.t.giveUp();
    int taken = 0;
    while (Slot * s = f.t.takeOrphan()) {
        CHECK(s->reason == EndReason::disconnect);
        f.t.finish(s);
        taken++;
    }
    CHECK(taken == 2);  // pending and inFlight
    Slot * s = f.t.publish(admitting);
    CHECK(s);
    f.t.finish(s);
    s = f.t.endDequeue(dequeuing, true);
    CHECK(s);
    f.t.finish(s);
    f.t.finish(completing);
    CHECK(f.used() == 0);
    CHECK(f.t.admit(1, 9, 99, 0, 100, &s) == AdmitResult::noClient);
}

static void secondClientIsRefusedAndEpochsDiffer()
{
    Fixture f;
    CHECK(f.t.connect() == 0);
    f.t.disconnect(f.epoch + 1);  // not the connected one
    CHECK(f.t.connected());
    f.t.disconnect(f.epoch);
    CHECK(f.t.connect() == f.epoch + 1);
}

static void failedDequeue()
{
    Fixture f;
    uint64_t s = f.pending(1, 7);
    CHECK(f.t.beginDequeue(f.epoch, 7, s));
    CHECK(!f.t.respond(f.epoch, 1, 7, s));
    Slot * mine = f.t.endDequeue(s, false);
    CHECK(mine && mine->reason == EndReason::failed);
}

static void foreignDequeue()
{
    Fixture f;
    uint64_t s = f.pending(1, 7);
    CHECK(!f.t.beginDequeue(f.epoch + 1, 7, s));
    CHECK(!f.t.beginDequeue(f.epoch, 8, s));
    CHECK(f.t.beginDequeue(f.epoch, 7, s));
    CHECK(!f.t.beginDequeue(f.epoch, 7, s));  // twice
}

static void fullTable()
{
    Fixture f;
    for (uint64_t i = 1; i <= 64; i++) {
        f.inFlight(1, i);
    }
    Slot * extra = nullptr;
    CHECK(f.t.admit(1, 65, 1000, 0, 100, &extra) == AdmitResult::noSlot && !extra);
    // A blocked completion keeps its slot; only finish() makes room.
    Slot * s = f.t.respond(f.epoch, 1, 1, 1);
    CHECK(s && s->state == TaskState::completing);
    CHECK(f.t.admit(1, 65, 1000, 0, 100, &extra) == AdmitResult::noSlot);
    f.t.finish(s);
    CHECK(f.t.admit(1, 65, 1000, 0, 100, &extra) == AdmitResult::admitted);
}

// MARK: - Every interleaving
//
// Two kernel tasks, two slots, one daemon restart.
// After each event the invariants are checked, and from every reachable state
// the remaining work is drained to prove no task can be left open.

struct Model {
    static constexpr int kTasks = 2;
    using T = TaskTable<Payload, 2>;
    enum Phase : uint8_t { unborn, admitted, returned, refused };

    T t;
    uint64_t clientEpoch = 0;
    int connects = 0;
    bool sameID = false;
    bool expired = false;
    Phase phase[kTasks] = {};
    bool copying[kTasks] = {};
    bool delivered[kTasks] = {};        // the daemon holds the descriptor
    uint64_t deliveredEpoch[kTasks] = {};
    int completions[kTasks] = {};
    bool completing[kTasks] = {};

    uint64_t id(int i) const { return sameID ? 7 : 7 + static_cast<uint64_t>(i); }
    static uint64_t seqOf(int i) { return static_cast<uint64_t>(i) + 1; }

    // The caller now owns `s` and issues the kernel completion.
    void own(T::Slot * s)
    {
        CHECK(s->state == TaskState::completing && s->reason != EndReason::none);
        int i = static_cast<int>(s->seq) - 1;
        CHECK(phase[i] == returned);  // never before UserProcessParallelTask returns
        CHECK(!copying[i]);           // never while the payload is being read
        completions[i]++;
        CHECK(completions[i] == 1);
        completing[i] = true;
    }

    void check() const
    {
        for (int i = 0; i < kTasks; i++) {
            int held = 0;
            TaskState state = TaskState::free_;
            for (uint32_t k = 0; k < T::capacity(); k++) {
                if (t.at(k).state != TaskState::free_ && t.at(k).seq == seqOf(i)) {
                    held++;
                    state = t.at(k).state;
                    CHECK(t.at(k).taskID == id(i));
                }
            }
            bool open = phase[i] == admitted ||
                (phase[i] == returned && (completions[i] == 0 || completing[i]));
            CHECK(held == (open ? 1 : 0));  // visible exactly while open
            CHECK((state == TaskState::completing) == completing[i]);
        }
    }

    std::string key() const
    {
        std::string k;
        auto add = [&](uint64_t v) { k += static_cast<char>(v < 255 ? v : 255); };
        add(t.connected()); add(t.accepting()); add(t.epoch()); add(clientEpoch); add(expired);
        for (uint32_t i = 0; i < T::capacity(); i++) {
            const auto & s = t.at(i);
            add(static_cast<uint8_t>(s.state)); add(static_cast<uint8_t>(s.reason));
            add(s.epoch); add(s.seq); add(s.deadline);
        }
        for (int i = 0; i < kTasks; i++) {
            add(phase[i]); add(copying[i]); add(delivered[i]); add(deliveredEpoch[i]);
            add(static_cast<uint64_t>(completions[i])); add(completing[i]);
        }
        return k;
    }
};

struct Event {
    std::string name;
    Model next;
};

static std::vector<Event> successors(const Model & m)
{
    std::vector<Event> out;
    auto step = [&](const std::string & name, auto && action) {
        Model n = m;
        std::string saved = trail;
        trail += " " + name;
        action(n);
        n.check();
        trail = saved;
        out.push_back({name, n});
    };
    for (int i = 0; i < Model::kTasks; i++) {
        const std::string tag = std::to_string(i);
        const uint64_t seq = Model::seqOf(i);
        // The kernel reuses an ID only once the previous task is closed.
        bool idFree = !m.sameID || i == 0 || m.completions[0] == 1 || m.phase[0] == Model::refused;
        if (m.phase[i] == Model::unborn && idFree) {
            step("admit" + tag, [&](Model & n) {
                Model::T::Slot * s = nullptr;
                AdmitResult r = n.t.admit(1, n.id(i), seq, 0, 10, &s);
                CHECK((r == AdmitResult::noClient) == !m.t.accepting());
                CHECK(r != AdmitResult::noSlot);
                n.phase[i] = r == AdmitResult::admitted ? Model::admitted : Model::refused;
            });
        }
        if (m.phase[i] == Model::admitted) {
            step("return" + tag, [&](Model & n) {
                n.phase[i] = Model::returned;
                if (auto * s = n.t.publish(seq)) n.own(s);
            });
            step("noBuffer" + tag, [&](Model & n) { CHECK(!n.t.fail(seq)); });
        }
        if (m.clientEpoch && !m.copying[i] && m.phase[i] != Model::unborn) {
            step("dequeue" + tag, [&](Model & n) {
                n.copying[i] = n.t.beginDequeue(n.clientEpoch, n.id(i), seq) != nullptr;
                if (n.copying[i]) n.deliveredEpoch[i] = n.clientEpoch;
            });
        }
        if (m.phase[i] == Model::returned) {
            step("notifyFailed" + tag, [&](Model & n) {
                if (auto * s = n.t.fail(seq)) n.own(s);
            });
        }
        if (m.copying[i]) {
            for (bool ok : {true, false}) {
                step((ok ? "copied" : "copyFailed") + tag, [&](Model & n) {
                    n.copying[i] = false;
                    n.delivered[i] = ok;
                    auto * s = n.t.endDequeue(seq, ok);
                    CHECK(ok || s);
                    if (s) n.own(s);
                });
            }
        }
        if (m.delivered[i]) {  // stays enabled: covers duplicate and late responses
            step("respond" + tag, [&](Model & n) {
                if (auto * s = n.t.respond(n.deliveredEpoch[i], 1, n.id(i), seq)) {
                    CHECK(s->seq == seq);
                    n.own(s);
                }
            });
            step("respondNewClient" + tag, [&](Model & n) {
                auto * s = n.t.respond(n.clientEpoch, 1, n.id(i), seq);
                CHECK(!s || n.clientEpoch == n.deliveredEpoch[i]);
                if (s) n.own(s);
            });
        }
        if (m.phase[i] == Model::admitted || m.phase[i] == Model::returned) {
            step("abort" + tag, [&](Model & n) {
                while (auto * s = n.t.takeAborted(1, n.id(i))) n.own(s);
            });
        }
        if (m.completing[i]) {
            step("completed" + tag, [&](Model & n) {
                for (uint32_t k = 0; k < Model::T::capacity(); k++) {
                    if (n.t.at(k).seq == seq) {
                        n.t.finish(const_cast<Model::T::Slot *>(&n.t.at(k)));
                        break;
                    }
                }
                n.completing[i] = false;
            });
        }
    }
    step("expire", [&](Model & n) {
        n.expired = true;
        while (auto * s = n.t.takeExpired(10)) n.own(s);
    });
    if (m.clientEpoch) {
        step("disconnect", [&](Model & n) {
            n.t.disconnect(n.clientEpoch);
            n.clientEpoch = 0;
            while (auto * s = n.t.takeOrphan()) {
                CHECK(s->reason == EndReason::lost && n.delivered[s->seq - 1]);
                n.own(s);
            }
        });
        // The daemon dies and never comes back.
    } else if (m.t.accepting()) {
        step("giveUp", [&](Model & n) {
            n.t.giveUp();
            while (auto * s = n.t.takeOrphan()) n.own(s);
            for (uint32_t k = 0; k < Model::T::capacity(); k++) {
                CHECK(n.t.at(k).state != TaskState::pending);
            }
        });
    }
    if (!m.clientEpoch && m.connects < 2) {
        step("connect", [&](Model & n) {
            n.clientEpoch = n.t.connect();
            n.connects++;
            CHECK(n.clientEpoch);
        });
    }
    return out;
}

// Finishes the calls already running, then lets every deadline pass. No help
// from the daemon: this is what must work when it is dead or silent.
static void drain(Model m)
{
    for (int i = 0; i < Model::kTasks; i++) {
        const uint64_t seq = Model::seqOf(i);
        if (m.phase[i] == Model::admitted) {
            m.phase[i] = Model::returned;
            if (auto * s = m.t.publish(seq)) m.own(s);
        }
        if (m.copying[i]) {
            m.copying[i] = false;
            if (auto * s = m.t.endDequeue(seq, true)) m.own(s);
        }
    }
    while (auto * s = m.t.takeExpired(10)) m.own(s);
    for (int i = 0; i < Model::kTasks; i++) {
        CHECK(m.phase[i] == Model::returned ? m.completions[i] == 1 : m.completions[i] == 0);
    }
}

static size_t explore(bool sameID)
{
    std::set<std::string> seen;
    std::vector<std::pair<Model, std::string>> work;
    Model start;
    start.sameID = sameID;
    seen.insert(start.key() + '0');
    work.push_back({start, ""});
    while (!work.empty()) {
        auto [m, path] = work.back();
        work.pop_back();
        trail = path + " | drain";
        drain(m);
        trail = path;
        for (auto & e : successors(m)) {
            if (seen.insert(e.next.key() + static_cast<char>('0' + e.next.connects)).second) {
                work.push_back({e.next, path + " " + e.name});
            }
        }
    }
    trail.clear();
    return seen.size();
}

static void removingATarget()
{
    TaskTable<int, 8> t;
    TaskTable<int, 8>::Slot * s = nullptr;
    const uint64_t epoch = t.connect();
    // seq 1 pending, 2 in flight, 3 admitting, 4 dequeuing; 5 is another target's
    for (uint64_t seq = 1; seq <= 5; seq++) {
        CHECK(t.admit(seq == 5 ? 1 : 0, seq, seq, 0, 100, &s) == AdmitResult::admitted);
        if (seq != 3) CHECK(!t.publish(seq));
    }
    CHECK(t.beginDequeue(epoch, 2, 2) && !t.endDequeue(2, true));
    CHECK(t.beginDequeue(epoch, 4, 4));

    int taken = 0;
    while (auto * mine = t.takeForTarget(0)) {
        CHECK(mine->seq == 1 || mine->seq == 2);
        CHECK(mine->reason == EndReason::disconnect);
        CHECK(t.holds(0));  // completing still counts
        t.finish(mine);
        taken++;
    }
    CHECK(taken == 2 && t.holds(0));
    auto * admitted = t.publish(3);
    CHECK(admitted && admitted->reason == EndReason::disconnect);
    t.finish(admitted);
    auto * dequeued = t.endDequeue(4, true);
    CHECK(dequeued);
    t.finish(dequeued);
    CHECK(!t.holds(0) && t.holds(1));
}

// The deadline passes while a kernel call of ours holds the task: decided at the
// deadline, reported once, and ended when the call returns, not before.
static void deadlineInsideAKernelCall()
{
    Fixture f;
    const uint64_t copying = f.admit(0, 1, 100);
    const uint64_t dequeuing = f.pending(0, 2, 100);
    CHECK(f.t.beginDequeue(f.epoch, 2, dequeuing));
    CHECK(!f.t.takeLate(99));
    CHECK(!f.t.takeExpired(100));
    CHECK(f.t.takeLate(100) && f.t.takeLate(100) && !f.t.takeLate(100));
    CHECK(f.used() == 2 && f.t.active());
    CHECK(!f.t.respond(f.epoch, 0, 2, dequeuing));
    Slot * first = f.t.publish(copying);
    CHECK(first && first->reason == EndReason::deadline);
    // Even a copy that worked: the caller answers with an error, so the daemon
    // never acts on what it was given.
    Slot * second = f.t.endDequeue(dequeuing, true);
    CHECK(second && second->reason == EndReason::deadline && !second->delivered);
    f.t.finish(first);
    f.t.finish(second);
    CHECK(f.used() == 0);
}

// A daemon dies and another takes over: it gets what was waiting, each task
// once, and never what the first one may have sent.
static void daemonRestart()
{
    Fixture f;
    const uint64_t waiting = f.pending(0, 1), sent = f.inFlight(0, 2);
    CHECK(f.t.takeUnnotified()->seq == waiting && !f.t.takeUnnotified());
    CHECK(!f.t.markNotified(waiting));
    f.t.disconnect(f.epoch);
    Slot * lost = f.t.takeOrphan();
    CHECK(lost && lost->seq == sent && lost->reason == EndReason::lost && !f.t.takeOrphan());
    f.t.finish(lost);
    const uint64_t retry = f.pending(0, 2);  // accepted with nobody connected
    CHECK(!f.t.beginDequeue(f.epoch, 1, waiting));  // the dead one gets nothing
    const uint64_t next = f.t.connect();
    CHECK(f.t.takeUnnotified() && f.t.takeUnnotified() && !f.t.takeUnnotified());
    CHECK(f.t.beginDequeue(next, 1, waiting) && !f.t.endDequeue(waiting, true));
    CHECK(f.t.beginDequeue(next, 2, retry) && !f.t.endDequeue(retry, true));
    CHECK(!f.t.respond(f.epoch, 0, 1, waiting));
    CHECK(f.t.respond(next, 0, 1, waiting) && f.t.respond(next, 0, 2, retry));
    CHECK(f.t.takeExpired(100) == nullptr);  // both completing

    Fixture g;  // waiting does not outlive the deadline
    g.pending(0, 1, 50);
    g.t.disconnect(g.epoch);
    CHECK(!g.t.takeOrphan() && g.t.takeExpired(50));

    Fixture h;  // given up on while it was still logging in: it serves all the same
    h.t.disconnect(h.epoch);
    const uint64_t slow = h.t.connect();
    h.t.giveUp();
    Slot * s = nullptr;
    CHECK(h.t.admit(0, 1, 99, 0, 100, &s) == AdmitResult::noClient);
    h.t.serve(h.epoch);  // the dead one has no say
    CHECK(!h.t.accepting());
    h.t.serve(slow);
    h.pending(0, 1);
}

static void goodAfterTheDeadline()
{
    Fixture f;
    const uint64_t s = f.inFlight(0, 1, 100);
    Slot * slot = f.t.takeExpired(100);
    CHECK(slot && slot->delivered);
    CHECK(!f.t.respond(f.epoch, 0, 1, s));
    f.t.finish(slot);
    CHECK(!f.t.respond(f.epoch, 0, 1, s));
}

using Targets = TargetTable<4>;

static void targetLifecycle()
{
    Targets t;
    CHECK(t.empty() && !t.accepts(0) && !t.accepts(4) && !t.accepts(~0ULL));
    CHECK(t.beginPublish(0) == PublishResult::refused);  // nobody claimed it
    CHECK(t.claim(0, 0) == ClaimResult::ok && t.empty());
    CHECK(t.claim(0, 7) == ClaimResult::ok && t.claim(0, 7) == ClaimResult::ok);
    CHECK(t.claim(0, 8) == ClaimResult::other);
    CHECK(!t.accepts(0));
    CHECK(t.beginPublish(0) == PublishResult::start && t.accepts(0) && t.exists(0));
    CHECK(t.beginPublish(0) == PublishResult::already);
    CHECK(t.beginRemove(0) && !t.accepts(0) && !t.beginRemove(0));
    CHECK(t.claim(0, 7) == ClaimResult::busy && t.claim(0, 0) == ClaimResult::busy);
    t.endRemove(0, true);
    CHECK(t.empty() && t.claim(0, 8) == ClaimResult::ok);
    CHECK(!t.beginRemove(0) && t.empty());  // claimed only: nothing to remove
}

static void failedRemovalKeepsTheId()
{
    Targets t;
    t.claim(1, 7);
    t.beginPublish(1);
    CHECK(t.beginRemove(1));
    t.endRemove(1, false);
    CHECK(t.count(TargetState::stuck) == 1 && !t.empty() && !t.accepts(1));
    CHECK(t.claim(1, 7) == ClaimResult::busy);  // not even the same LUN
    CHECK(t.claim(1, 8) == ClaimResult::busy && t.claim(1, 0) == ClaimResult::busy);
    CHECK(t.beginPublish(1) == PublishResult::refused);
    CHECK(t.claim(2, 7) == ClaimResult::ok);  // the others are not affected
    CHECK(t.beginRemove(1));                  // it can be tried again
    t.endRemove(1, true);
    CHECK(t.claim(1, 8) == ClaimResult::ok);
}

static void failedCreationAndRefusals()
{
    Targets t;
    t.claim(0, 7);
    t.beginPublish(0);
    t.publishFailed(0);
    CHECK(!t.accepts(0) && !t.exists(0) && t.beginPublish(0) == PublishResult::start);
    // Removal asked for before the creation is known to have failed.
    CHECK(t.beginRemove(0));
    t.publishFailed(0);
    CHECK(!t.exists(0) && t.claim(0, 0) == ClaimResult::busy);
    t.refusalStarted(0);
    CHECK(t.refusing(0) && !t.refusing(1));
    t.refusalEnded(0);
    t.refusalEnded(0);
    CHECK(!t.refusing(0));
    t.endRemove(0, true);
    CHECK(t.empty());
}

// The timer is refused every other time: some clock is always left running
// while tasks are held, and every task still ends at its deadline.
static void refusedTimerDoesNotStopTheDeadlines()
{
    Fixture f;
    DeadlineTicker ticker;
    uint64_t now = 0, timerAt = 0, fallbackAt = 0;
    int arms = 0, ended = 0;
    auto arm = [&] { (++arms % 2 ? fallbackAt : timerAt) = now + 1; };
    CHECK(!ticker.wantsArm(false) && !ticker.armed());
    for (uint64_t id = 1; id <= 3; id++) {
        f.inFlight(0, id, id * 10);
        if (ticker.wantsArm(true)) {
            arm();
        }
    }
    CHECK(arms == 1);
    for (now = 1; now <= 40; now++) {
        CHECK(!f.t.active() || timerAt == now || fallbackAt == now);
        if (timerAt != now && fallbackAt != now) {
            continue;
        }
        ticker.fired();
        while (Slot * slot = f.t.takeExpired(now)) {
            CHECK(slot->deadline == now);
            f.t.finish(slot);
            ended++;
        }
        if (ticker.wantsArm(f.t.active())) {
            arm();
        }
    }
    CHECK(ended == 3 && !ticker.armed());
    CHECK(ticker.wantsArm(true));
}

static void bufferLimits()
{
    const auto dma = TransferLimits::forController(false);
    const auto software = TransferLimits::forController(true);
    CHECK(dma.segments == 1 && dma.bytes == 16384);
    CHECK(software.segments > 1 && software.bytes == 1024 * 1024);
    CHECK(dma.fits(16384, 16384) && !dma.fits(16385, 1048576));
    for (uint64_t size : {512, 16384, 16896, 65536, 262144, 1048576}) {
        CHECK(software.fits(size, size));
        CHECK(software.fits(size, size + 4096));
        CHECK(!software.fits(size, size - 1));
    }
    CHECK(!software.fits(1048577, 1048577));
}

int main()
{
    bufferLimits();
    normalAndDuplicateResponse();
    staleResponseAfterIdReuse();
    foreignResponse();
    deadlineAndResponseInBothOrders();
    lostNotification();
    endedWhileAdmitting();
    failedByTheDext();
    deliveredFlag();
    zeroedMemoryIsAnEmptyTable();
    disconnectInEveryState();
    secondClientIsRefusedAndEpochsDiffer();
    failedDequeue();
    foreignDequeue();
    fullTable();
    removingATarget();
    deadlineInsideAKernelCall();
    goodAfterTheDeadline();
    daemonRestart();
    targetLifecycle();
    failedRemovalKeepsTheId();
    failedCreationAndRefusals();
    refusedTimerDoesNotStopTheDeadlines();
    size_t distinct = explore(false), reused = explore(true);
    std::printf("TaskTable: 23 cases, %zu + %zu states explored, all invariants hold\n",
                distinct, reused);
}
