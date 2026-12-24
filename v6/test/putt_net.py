"""Putt Online on several pretend calculators at once, joined by a pretend message server that is slow and
   sometimes loses a message.   python3 putt_net.py"""
import os, random, sys
from sim import Sim, Device
HERE = os.path.dirname(os.path.abspath(__file__)); APP = os.path.join(HERE, "..", "calculator", "out", "nlink_putt.lua")

class Net:
    """The message server: delivers to every other calculator on the channel after 60 to 400 ms."""
    def __init__(self, loss=0.0): self.devs, self.queue, self.t, self.loss, self.count = [], [], 0, loss, 0
    def send(self, src, chan, text):
        self.count += 1
        assert len(text) < 200 and "\t" not in text, text
        for d in self.devs:
            if d is not src and chan in d.bus and not d.off and not src.off and random.random() >= self.loss:
                self.queue.append((self.t + random.randint(60, 400), d, "BUS %s\t%s\t%s" % (chan, src.id, text)))
    def step(self, ms):
        self.t += ms
        for q in [q for q in self.queue if q[0] <= self.t]: self.queue.remove(q); q[1].event(q[2])
class Player:
    def __init__(self, net, i, name):
        self.net, self.name = net, name; d = self.d = Device(); d.id = "a%db%d" % (i, i); d.off = False; net.devs.append(d)
        d.on_bus = lambda chan, text="": net.send(d, chan, text)
        s = self.s = Sim(APP, d, scale=2); s.lua.execute("PG = Kit.apps[1].G"); s.run(400)
    def g(self, e): return self.s.ev("PG." + e)
    def key(self, n): self.s.key(n)
    def menu(self, row):
        for _ in range(row): self.key("arrowDown")
        self.key("enterKey")
def run(net, ps, ms):
    for _ in range(ms // 60):
        net.step(60)
        for p in ps: p.s.step(1)
def gather(names, loss=0.0, course=4):
    net = Net(loss); ps = [Player(net, i + 1, n) for i, n in enumerate(names)]
    for p in ps: p.s.lua.execute("PG.course = %d" % course)
    ps[0].menu(0); ps[0].s.type(names[0]); ps[0].key("enterKey"); run(net, ps, 1500); code = ps[0].g("code")
    for p in ps[1:]: p.menu(1); p.s.type(p.name); p.key("enterKey"); p.s.type(code.lower()); p.key("enterKey"); run(net, ps, 900)
    run(net, ps, 7000 if loss else 3500); return net, ps
def best_putt(p, tries):
    """aims like a decent player: tries putts on a copy of the ball and keeps the closest"""
    p.s.lua.execute("PG.test(%d)" % tries); p.key("enterKey")
def play(net, ps, limit=900000, idle=(), watch=None):
    t = 0
    while t < limit and not all(p.g("st") == "card" and p.g("no") == p.g("last") for p in ps if not p.d.off and p not in idle):
        for p in ps:
            if p not in idle and p.g("state") == "play" and p.g("st") == "aim" and random.random() < .08: best_putt(p, 40)
        run(net, ps, 300); t += 300
        if watch: watch(t)
    return t
def cards(p): return p.s.ev('(function() local o={} for _,q in ipairs(PG.list) do local s=q.name..":" for i=PG.first,PG.last do s=s..(q.scores[i] or "-").."," end o[#o+1]=s end return table.concat(o," ") end)()')

if __name__ == "__main__":
    bad = []
    def ok(c, m, note=""):
        print("ok:  " if c else "FAIL:", m, note)
        if not c: bad.append(m)
    random.seed(4)
    net, ps = gather(["Otis", "Maya"]); ok(all(p.g("state") == "lobby" and p.s.ev("#PG.list") == 2 for p in ps), "two calculators meet in the lobby with a 4 letter code")
    ps[1].key("enterKey"); ok(ps[1].g("state") == "lobby", "only the host can start")
    ps[0].key("enterKey"); run(net, ps, 1500); ok(all(p.g("state") == "play" for p in ps), "the host starts it for everyone")
    drift = []
    def w(t):
        if all(p.g("st") == "aim" for p in ps) and ps[0].g("no") == ps[1].g("no"): drift.append(abs(ps[0].g("t") - ps[1].g("t")))
    n0 = net.count; t = play(net, ps, watch=w); run(net, ps, 2000)
    ok(cards(ps[0]) == cards(ps[1]) and "-" not in cards(ps[0]), "both end with the same scorecard", cards(ps[0])); ok(max(drift) < 1.2, "the windmills stay together", "worst %.2f s" % max(drift))
    ok((net.count - n0) / (t / 1000) < 2, "light on messages", "%.2f a second for two players" % ((net.count - n0) / (t / 1000)))
    ps[0].key("enterKey"); run(net, ps, 2500); ok(all(p.g("state") == "lobby" for p in ps), "the host takes everyone back to the lobby")
    ps[0].key("enterKey"); run(net, ps, 1500); ok(all(p.g("state") == "play" and p.g("no") == 4 for p in ps), "and can start again")

    net, ps = gather(["Otis", "Maya", "Jt", "Kim"], loss=0.15); ok(all(p.s.ev("#PG.list") == 4 for p in ps), "four calculators, 15% of messages lost")
    late = Player(net, 9, "Late"); late.menu(1); late.s.type("Late"); late.key("enterKey"); late.s.type(ps[0].g("code")); late.key("enterKey"); run(net, ps + [late], 9000)
    ok(late.g("state") == "menu", "a fifth player is told it is full")
    ps[0].key("enterKey"); run(net, ps, 8000); ok(all(p.g("state") == "play" for p in ps), "everyone gets the start, even when the message was lost", [p.g("state") for p in ps])
    play(net, ps); run(net, ps, 12000); ok(len({cards(p) for p in ps}) == 1 and "-" not in cards(ps[0]), "all four agree on every score", cards(ps[0]))

    net, ps = gather(["Otis", "Maya", "Jt"]); ps[0].key("enterKey"); run(net, ps, 1500); ps[0].d.off = True; play(net, ps); run(net, ps, 4000)
    ok(all(p.g("st") == "card" and p.g("no") == 6 for p in ps[1:]) and cards(ps[1]).split()[1:] == cards(ps[2]).split()[1:], "the host drops out and the others finish", cards(ps[1]))
    net, ps = gather(["Otis", "Maya"]); ps[0].key("enterKey"); run(net, ps, 1500); t = play(net, ps, idle=(ps[1],)); ok(t < 400000 and ps[0].g("no") == 6, "a player who walks away does not hold up the round", "%d s" % (t // 1000))
    net, ps = gather(["Otis", "Maya"]); ps[1].key("escapeKey"); run(net, ps, 1000); ok(ps[0].s.ev("#PG.list") == 1 and ps[1].g("state") == "menu", "leaving the lobby frees the place")
    p = ps[0]; junk = ["", "P", "P9999.1.1.1.a.1.1", "H4.1.0.0.0.99999.1", "N99", "N-1", "S1.99.1|a=b", "S4.6.4|", "L4.6|zz=" + "x" * 90, "P4.1.99999.-99999.d.5.ZZZ", "Q", "B" + p.d.id, "J" + "\x01\xff<b>"]
    try:
        for state in range(2):
            for j in junk * 3:
                for frm in ("a2b2", "zzzz"): p.d.event("BUS pt.%s\t%s\t%s" % (p.g("code"), frm, j)); p.s.run(120)
            ps[1].menu(0); run(net, ps, 200); p.key("enterKey"); run(net, ps, 900)
        ok(True, "nonsense messages are ignored")
    except Exception as e: ok(False, "nonsense messages are ignored", str(e)[:300])
    print("\n" + ("ALL PASS" if not bad else "FAILED: " + "; ".join(bad))); sys.exit(bool(bad))
