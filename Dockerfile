FROM ubuntu:22.04

# Install dependencies
RUN apt-get update && \
    apt-get install -y \
    curl \
    ca-certificates \
    jq \
    unzip \
    && rm -rf /var/lib/apt/lists/*

# Install rclone
RUN curl -O https://downloads.rclone.org/rclone-current-linux-amd64.zip && \
    unzip rclone-current-linux-amd64.zip && \
    cd rclone-*-linux-amd64 && \
    cp rclone /usr/bin/ && \
    chown root:root /usr/bin/rclone && \
    chmod 755 /usr/bin/rclone && \
    cd .. && \
    rm -rf rclone-*-linux-amd64*

# Create working directory
WORKDIR /app

# Copy the task script
COPY task.sh /app/task.sh
RUN chmod +x /app/task.sh

# Set environment variables that will be provided by Batch
ENV STORAGE_ACCOUNT_NAME="" \
    STORAGE_ACCOUNT_KEY="" \
    AZ_BATCH_JOB_ID="" \
    AZ_BATCH_TASK_ID=""

# Run the task script
ENTRYPOINT ["/app/task.sh"]
