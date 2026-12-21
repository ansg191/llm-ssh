# A throwaway SSH server for Tern's integration and UI tests. scripts/test.sh builds and runs it.
FROM alpine:3.22
RUN apk add --no-cache openssh-server bash \
 && ssh-keygen -A \
 && adduser -D -s /bin/bash tern \
 && echo 'tern:*' | chpasswd -e \
 && mkdir -p /home/tern/.ssh \
 && chown tern:tern /home/tern/.ssh \
 && chmod 700 /home/tern/.ssh \
 && printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' >> /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh
EXPOSE 22
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
