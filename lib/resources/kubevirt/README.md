# Why there is a private key in the repository

`vagrant_insecure_key` is the **published Vagrant "insecure" key pair** (HashiCorp's
well-known default, created for the vagrant user of every Vagrant base box), ed25519 half.
SecGen's base images deliberately install its public half in the `vagrant` user's
`authorized_keys`, which is what lets the KubeVirt provider provision a freshly cloned
lab VM over `virtctl ssh` with no key-injection step.

`vagrant_insecure_key_rsa` is the original RSA half of the same published key set, the only
one older boxes accept. It is used for nothing but logging in to the Stretch box while the
Buster golden image is derived from it (see 'Derived: Buster' in README-KubeVirt.md); the
derive script adds the ed25519 key. Both match HashiCorp's published `keys/vagrant.pub`.

It is public knowledge by design and is **not a secret**: every Vagrant box on the
internet that has not regenerated its key trusts it. It confers access to nothing beyond
a disposable lab VM built from a SecGen base image - which is also why lab VMs must never
hold anything worth protecting.

If you would rather not carry it, pass `--kubevirt-ssh-key <path>` (or set
`options[:kubevirtsshkey]`) to use a different key, and make sure the matching public key
is present in the base image's `vagrant` account.
