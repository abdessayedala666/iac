FROM python:3.9-slim

# 'ab' (Apache Bench) is used by generate-votes.sh
RUN apt-get update && \
    apt-get install -y --no-install-recommends apache2-utils && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /seed
COPY . .

# Create the 'posta' and 'postb' payload files
RUN python make-data.py

CMD ["sh", "generate-votes.sh"]
