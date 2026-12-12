//! The node YAML: FIPS Node's v4 starter shape. Leaf-only, one peer (the
//! btcforplebs droplet, dialed straight over UDP), Nostr rendezvous that only
//! answers configured peers and advertises nothing, `.fips` names on (the
//! responder is what teaches the node a far key, see `Mesh::learn`).

pub const STARTER: &str = r#"node:
  leaf_only: true
  rendezvous:
    nostr:
      enabled: true
      advertise: false
      policy: configured_only
      share_local_candidates: false
      advert_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
      dm_relays: ["wss://relay.primal.net", "wss://relay.btcforplebs.com"]
dns:
  enabled: true
transports:
  udp:
    bind_addr: "0.0.0.0:0"
    advertise_on_nostr: false
    public: false
peers:
  - npub: "npub1emh5ltshpq4fc304pm8gl7pxtfmpqqgz2xcm8kqm4mxwlde7zupqgrma73"
    alias: "FIPS Public (btcforplebs)"
    addresses:
      - transport: udp
        addr: "162.243.8.222:2121"
    connect_policy: auto_connect
    via_nostr: false
"#;
