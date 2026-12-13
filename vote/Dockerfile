FROM python:3.11-slim

WORKDIR /usr/local/app

# Install dependencies first (better layer caching)
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Copy the app (app.py, templates/, static/)
COPY . .

EXPOSE 5000

CMD ["python", "app.py"]
