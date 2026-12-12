/// The family-wide `__pug_<projectId>_<name>__` key scheme.
struct StorageKeys: Sendable {
  let session: String
  let profile: String
  let externalId: String
  let queue: String
  let consent: String
  let lastVersion: String
  let keptIdentify: String

  init(projectId: String) {
    func key(_ name: String) -> String {
      "__pug_\(projectId)_\(name)__"
    }
    session = key("session")
    profile = key("profile")
    externalId = key("external_id")
    queue = key("queue")
    consent = key("consent")
    lastVersion = key("last_version")
    keptIdentify = key("kept_identify")
  }

  var all: [String] {
    [session, profile, externalId, queue, consent, lastVersion, keptIdentify]
  }

  /// Keys whose presence shows the SDK has run on this device before, which tells an upgrade from a fresh install.
  /// Consent is a preference rather than activity (and outlives an opt-out purge), the last version is what install
  /// detection is deciding, and the kept identify() is left out so that install detection reads what it read before.
  var priorActivity: [String] {
    [session, profile, externalId, queue]
  }
}
