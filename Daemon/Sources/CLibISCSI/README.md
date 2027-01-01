# libiscsi

The `lib` and `include` directories of [libiscsi](https://github.com/sahlberg/libiscsi)
1.20.3 (commit `46631b9`), without `iser.c` (RDMA) and `sync.c` (blocking calls,
which leave a pointer to their stack in the context when the connection fails).
`private/config.h` stands for the output of its configure script.

Five changes, marked `iSCSIKit`:

- Queueing a command does not send it at once. That also ran inside callbacks,
  and when sending failed or a timeout was due it freed the reply that was being
  processed.
- The padding of a reply is not read as part of its data. Linux LIO does not fill
  it with zeros, and mutual CHAP failed with it for some lengths of the user name.
- A connection can be bound to one network interface on macOS.
- The tag of the portal group is kept from the login.
- The system's error is kept when a connection cannot be made.

Licensed under the LGPL 2.1 or later (`LICENCE-LGPL-2.1.txt`); `lib/md5.c` is in
the public domain. The rest of iSCSIKit is under the MIT License.
