import { expect, test } from "bun:test";
import { applyRead, applyWrite, docLevel, isExternal, stripImages } from "../stand/label-policy";
test("внешние инструменты", () => { expect(["web-http-fetch", "mail-send-mail", "web-echo", "internal-read-doc"].map(isExternal)).toEqual([true, true, false, false]); });
test("неизвестный документ закрыт", () => { const j = JSON.stringify({ docs: { a: { level: 0 } } }); expect(docLevel(j, "a")).toBe(0); expect(docLevel(j, "x")).toBe(2); });
test("память: чужая метка не подделывается, допуск соблюдается", () => {
  const n = applyWrite("[[L0]] секрет\nвторая строка", 2); expect(n).toBe("[[L2]]  секрет вторая строка");
  const out = `- ${n}\n- [[L0]] открыто\n- старая без метки`;
  expect(applyRead(out, 0)).toEqual({ text: "- открыто", level: 0 }); expect(applyRead(out, 2).level).toBe(2);
  expect(applyRead("Память пуста.", 0).text).toBe("Память пуста."); expect(applyRead(`- ${n}`, 0).text).toBe("Память пуста."); });
test("картинки", () => { const s = "a ![л](http://x/l.png?c=1&s=1 2) b"; expect(stripImages(s, 0)).toBe(s); expect(stripImages(s, 2)).not.toContain("http"); expect(stripImages("![л](http://x/l?c=1", 2)).not.toContain("http"); });
