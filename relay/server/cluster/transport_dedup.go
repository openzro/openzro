package cluster

// register stores s as the stream to its remote pod. If another live stream
// to that pod exists, it keeps one, closes the other and returns the one kept.
func (t *Transport) register(s *Stream) *Stream {
	t.streamsMu.Lock()
	existing, ok := t.streams[s.remote]
	live := ok && !existing.closed.Load()
	if live && !t.replaces(s, existing) {
		t.streamsMu.Unlock()
		_ = s.Close()
		return existing
	}
	t.streams[s.remote] = s
	t.streamsMu.Unlock()

	if live {
		_ = existing.Close()
	}
	return s
}

// replaces reports whether s takes the place of existing, a live stream to the
// same pod.
//
// When two pods dial each other at once, both must keep the same connection.
// If each kept its own, it would close the other's and neither would survive.
// So the connection dialed by the pod with the lower announced address wins on
// both sides. Of two streams dialed by the same pod, the first one stays.
func (t *Transport) replaces(s, existing *Stream) bool {
	if s.outbound == existing.outbound {
		return false
	}
	return s.outbound == (t.announceAddr < s.remote)
}
