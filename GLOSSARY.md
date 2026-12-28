# LibrePod Marketplace

The apps and platform services a LibrePod device runs, and how they are installed, configured and kept across the device's life.

## Language

### Lifecycle

**Device**:
One LibrePod machine, running the whole platform and every app installed on it.
_Avoid_: box, node, cluster (when you mean the machine)

**Reinstall**:
An app uninstalled and installed again on the same **Device**; its volumes and stored settings survive.
_Avoid_: redeploy, reinstall with data kept

**Device restore**:
Backed-up volumes put onto a freshly set-up **Device**, on the same or new hardware; everything not on those volumes starts fresh.
_Avoid_: restore onto a rebuilt cluster, restore onto a second cluster, migration

**Handover**:
The point in a **Device**'s first boot after which its secrets store may hold app or user data. Before it, the store holds nothing that cannot be recreated, so the **Device** may discard and rebuild it on its own.
_Avoid_: bootstrap complete, initialized (OpenBao's own "initialized" happens earlier)

### Access

**Break-glass**:
An admin login kept for when the normal admin login is broken.
_Avoid_: emergency token, backdoor
