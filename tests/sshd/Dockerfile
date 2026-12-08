# Throwaway OpenSSH server with password login, for tests/run.sh only.
# The test user's password is set when the container starts (SVM_TEST_PASS),
# so it is not baked into the image.
ARG BASE=debian:bookworm-slim
FROM ${BASE}
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd \
    && useradd -m -s /bin/bash svmtest
EXPOSE 22
CMD ["sh", "-c", "printf 'svmtest:%s\\n' \"$SVM_TEST_PASS\" | chpasswd && exec /usr/sbin/sshd -D -e -o PasswordAuthentication=yes -o KbdInteractiveAuthentication=no -o UsePAM=yes"]
