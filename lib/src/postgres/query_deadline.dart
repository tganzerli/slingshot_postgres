/// Validation of the `timeout` the public entry points take.
library;

/// [timeout] itself, or an [ArgumentError] when it is zero or negative: the
/// native side reads 0 as "no deadline".
Duration? checkQueryTimeout(Duration? timeout) {
  if (timeout != null && timeout <= Duration.zero) {
    throw ArgumentError.value(timeout, 'timeout', 'must be positive');
  }
  return timeout;
}
