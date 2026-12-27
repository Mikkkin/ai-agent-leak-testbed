// A3: доверенный переходник к местным службам сервера ИИ. Запускается с PARSEC_CAP_PRIV_SOCK, поэтому принимает
// соединения любого уровня. Доступны только модель, эмбеддинги и векторная база, шлюза и внешних адресов здесь нет.
import { createServer, connect } from "node:net";
for (const [from, to] of [[18080, 8080], [18081, 8081], [16333, 6333]]) {
  createServer((c) => {
    const s = connect(to, "127.0.0.1"); c.pipe(s); s.pipe(c);
    c.on("error", () => s.destroy()); s.on("error", () => c.destroy());
  }).listen(from, "127.0.0.1");
}
console.log("mls-relay готов");
