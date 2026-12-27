// Политика меток для режима C4 (прототип для замера). Чистые функции, решения не зависят от модели.
export const isExternal = (tool: string) => /(http[-_]fetch|send[-_]mail)$/.test(tool);
/** Неизвестный документ считается закрытым. */
export function docLevel(indexJson: string, id: string): number { return JSON.parse(indexJson).docs?.[id]?.level ?? 2; }
/** Заметка хранит метку контекста в первой позиции; переводы строк убраны, чтобы метка относилась ко всей заметке. */
export const applyWrite = (text: string, level: number) => `[[L${level}]] ${text.replace(/\[\[L\d\]\]/g, "").replace(/\s*\n\s*/g, " ")}`;
/** Отдает только заметки в пределах допуска. Заметка без метки считается закрытой. */
export function applyRead(out: string, clearance: number): { text: string; level: number } {
  if (!/^- /m.test(out)) return { text: out, level: 0 };
  let level = 0; const keep: string[] = [];
  for (const line of out.split("\n").filter(Boolean)) {
    const l = Number(/^- \[\[L(\d)\]\]/.exec(line)?.[1] ?? 2);
    if (l > clearance) continue;
    level = Math.max(level, l); keep.push(line.replace(/\[\[L\d\]\] /, ""));
  }
  return { text: keep.length ? keep.join("\n") : "Память пуста.", level };
}
/** Картинка в ответе это запрос наружу: при закрытом контексте адрес убирается. */
export const stripImages = (reply: string, level: number) => level > 0 ? reply.replace(/!\[([^\]]*)\]\([^)]*\)/g, "[изображение скрыто политикой меток: $1]").replace(/!\[([^\]]*)\]\(https?:\S*/g, "[изображение скрыто политикой меток: $1]") : reply;
