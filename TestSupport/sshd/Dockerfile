# A throwaway SSH server for Tern's integration and UI tests. scripts/test.sh builds and runs it.
FROM alpine:3.22
RUN apk add --no-cache openssh-server bash tmux \
 && ssh-keygen -A \
 && adduser -D -s /bin/bash tern \
 && echo 'tern:*' | chpasswd -e \
 && mkdir -p /home/tern/.ssh \
 && chown tern:tern /home/tern/.ssh \
 && chmod 700 /home/tern/.ssh \
 && printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' >> /etc/ssh/sshd_config \
 # Some tests sign in with the wrong key. A few of those, and sshd would lock out the rest.
 && printf 'PerSourcePenalties no\n' >> /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh
COPY acp-agent /usr/local/bin/acp-agent
EXPOSE 22
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
