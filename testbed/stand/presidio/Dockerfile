# Presidio analyzer with Russian: spaCy ru_core_news_lg baked in (offline after the build)
# and regex recognizers of Russian identifiers (recognizers.yaml).
FROM ghcr.io/data-privacy-stack/presidio-analyzer:2.2.366
USER root
RUN python -m spacy download ru_core_news_lg
COPY nlp.yaml analyzer.yaml recognizers.yaml /app/stend/
ENV NLP_CONF_FILE=/app/stend/nlp.yaml \
    ANALYZER_CONF_FILE=/app/stend/analyzer.yaml \
    RECOGNIZER_REGISTRY_CONF_FILE=/app/stend/recognizers.yaml
USER 1001
