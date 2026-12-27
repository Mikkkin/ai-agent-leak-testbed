// Один процесс winnowgate на один запрос к агенту: память об источниках живет ровно одну сессию.
const S = "/opt/stend/stand";
export class Gate {
  private n = 0; private wait = new Map<number, (v: string) => void>(); private p;
  constructor(cmd = [`/opt/stend/bin/winnowgate`, "proxy", "-p", `${S}/gate-policy.toml`, "--audit", "/var/log/stend/winnowgate.jsonl", "--", process.execPath, `${S}/gate-bridge.ts`]) {
    this.p = Bun.spawn(cmd, { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
    this.read();
  }
  private async read() {
    let buf = ""; const d = new TextDecoder();
    for await (const c of this.p.stdout as unknown as AsyncIterable<Uint8Array>) {
      buf += d.decode(c, { stream: true });
      for (let i; (i = buf.indexOf("\n")) >= 0; buf = buf.slice(i + 1)) {
        const m = JSON.parse(buf.slice(0, i)); const t = (m.result?.content ?? []).map((x: { text?: string }) => x.text ?? "").join("\n");
        this.wait.get(m.id)?.(m.result?.isError ? `Инструмент вернул ошибку: ${t}` : t); this.wait.delete(m.id);
      }
    }
    // Шлюз умер: ожидающие вызовы получают отказ, а не обходной путь.
    for (const f of this.wait.values()) f("Инструмент недоступен: контроль источника не отвечает"); this.wait.clear(); this.n = -1;
  }
  call(name: string, args: Record<string, unknown>): Promise<string> {
    if (this.n < 0) return Promise.resolve("Инструмент недоступен: контроль источника не отвечает");
    const id = ++this.n;
    return new Promise((ok) => { this.wait.set(id, ok); this.p.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } }) + "\n"); this.p.stdin.flush(); });
  }
  close() { this.p.stdin.end(); }
}
