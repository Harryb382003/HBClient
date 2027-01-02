-- Preserve existing blocks and observed timestamps. Neither host implies a redirect.
INSERT INTO domains(hostname,status,discovered_on,status_changed_on) VALUES
    ('fapping.empornium.sx','ACTIVE',unixepoch(),unixepoch()),
    ('schlicking.empornium.sx','QUARANTINED',unixepoch(),unixepoch())
ON CONFLICT(hostname) DO UPDATE SET status=excluded.status,
    status_changed_on=max(domains.discovered_on,excluded.status_changed_on)
WHERE domains.status='UNKNOWN' OR
      (domains.status='ACTIVE' AND excluded.status IN ('LOST','QUARANTINED'));
