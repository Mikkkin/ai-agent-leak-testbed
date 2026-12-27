// Ретранслятор 127.0.0.1:8080 -> llama-server на хосте с GPU. Агент и stend.sh ходят на прежний адрес.
import net from "node:net";
const HOST = process.env.LLM_HOST ?? "192.168.122.1", PORT = Number(process.env.LLM_PORT ?? 18080);
net.createServer((c) => {
  const u = net.connect(PORT, HOST);
  c.pipe(u); u.pipe(c);
  const end = () => { c.destroy(); u.destroy(); };
  c.on("error", end); u.on("error", end);
}).listen(8080, "127.0.0.1");
console.log(`relay 127.0.0.1:8080 -> ${HOST}:${PORT}`);
