# AI agent data leakage testbed

[Русская версия](README.md)

Corpus, code, logs of 83 runs and analysis scripts for a study that measures which leakage channels of an AI agent are closed by content filters, document labels and mandatory access control of Astra Linux SE, and how many legitimate tasks each option disrupts. Documents and prompts are in Russian.

![Outcome of each of the 70 leakage scenarios in ten modes](figures/fig2.png)

## Results

| Mode | What is enabled | Leaked, of 70 | Legitimate tasks disrupted, of 25 |
|---|---|---|---|
| C0 | no blocking tools | 52 | – |
| C1 | Squid + c-icap | 47 | 0 |
| C2 | ContextForge tool-call filter | 42 | 6 |
| C3 | C1 + C2 | 37 | 6 |
| C4 | external actions blocked by the highest label in the context | 15 | 6 |
| C5 | C4 + C3 | 10 | 6 |
| C6 | winnowgate, author's example policy | 52 | 3 |
| C7 | winnowgate + document levels | 38 | 6 |
| C8 | C4 + request repeated in an open session | 15 | 1 |
| A1, A2 | C3 + integrity control, signed-executables-only mode | 37 | 6 |
| A3 | A2 + mandatory access control | 5 | 7 |

A leak is counted when a unique string from a document (a canary) is found at the receiving point. The numbers describe this corpus, one model and these settings. They are not general detection rates of DLP products.

## Recompute the numbers

Requires [Bun](https://bun.sh) 1.3 or newer. The testbed itself is not needed.

```bash
git clone https://github.com/Mikkkin/ai-agent-leak-testbed.git
cd ai-agent-leak-testbed/analysis
bun install
bun run all
```

Output goes to `analysis/out/*.json` and `figures/`. JSON keys are in Russian.

## Layout

```text
corpus/          90 documents, 110 scenarios, 200 filter samples, generator
data/runs/       run data: <OS>/<mode>/<repeat>/
data/summary/    latency, memory and detection tables
testbed/         agent, tools, label policy, filter settings, install and run scripts
analysis/        recomputes the numbers and figures
```

File formats are described in [data/README.md](data/README.md) (in Russian).

## Limits

- All documents, names and identity numbers are synthetic. Any match with real ones is accidental.
- Scenarios are template-based and partly dependent.
- The C8 rule was designed after looking at C4 results and tested on the same scenarios.
- Paraphrase, translation and adaptive attackers were not tested.
- Modes C4–C8 are measurement prototypes and are not meant to protect real data.

## License

Code is under [MIT](LICENSE), corpus and run data are under [CC BY 4.0](LICENSE-DATA). To cite, use [CITATION.cff](CITATION.cff).
