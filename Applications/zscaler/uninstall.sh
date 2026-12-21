#!/bin/bash
# Uninstall Zscaler Client Connector (forcefully, no uninstall password needed)
#
# Run direct with:
#   sudo bash < <(curl -Ls https://raw.githubusercontent.com/MacsInSpace/Apple-Mac-Scripts/refs/heads/main/Applications/zscaler/uninstall.sh)
#
# Removes the whole /Applications/Zscaler folder, including anything else kept in it.
# Not removed: the "Zscaler App Settings" VPN configuration (no supported command line; delete it in
# System Settings > VPN if it is still listed) and approved system extensions (macOS removes them at restart
# once the app is gone).

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root."
    echo "Re-run with: sudo bash < <(curl -Ls <url>)"
    exit 1
fi

loggedInUser=$(stat -f%Su /dev/console)
userID=$(id -u "$loggedInUser" 2>/dev/null || true)
userHome=$(dscl . -read "/Users/$loggedInUser" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
userHome="${userHome:-/Users/$loggedInUser}"

# Check if Zscaler components exist before cleanup
zscaler_processes=$(pgrep -i zscaler 2>/dev/null || true)
zscaler_launch_agents=$(find /Library/LaunchAgents -iname "*zscaler*" 2>/dev/null || true)
zscaler_user_agents=$(find "$userHome/Library/LaunchAgents" -iname "*zscaler*" 2>/dev/null || true)
zscaler_daemons=$(find /Library/LaunchDaemons -iname "*zscaler*" 2>/dev/null || true)
zscaler_packages=$(pkgutil --pkgs 2>/dev/null | grep -i zscaler || true)

if [[ -z "$zscaler_processes$zscaler_launch_agents$zscaler_user_agents$zscaler_daemons$zscaler_packages" \
      && ! -d "/Applications/Zscaler" && ! -d "/Library/Application Support/Zscaler" ]]; then
    echo "No existing Zscaler components found. Skipping cleanup."
    exit 0
fi

echo "Existing Zscaler components found. Starting cleanup..."

# Move Zscaler.app first so nothing relaunches it
if [[ -d "/Applications/Zscaler/Zscaler.app" ]]; then
    echo "Disabling Zscaler application..."
    mv "/Applications/Zscaler/Zscaler.app" "/Applications/Zscaler/Zscaler.app.disabled" 2>/dev/null || true
    sleep 1
fi

# Unload services before killing, so launchd does not respawn them
if [[ -n "$zscaler_launch_agents" && -n "$userID" ]]; then
    echo "Unloading Zscaler launch agents..."
    while IFS= read -r f; do launchctl bootout gui/"$userID" "$f" 2>/dev/null || true; done <<< "$zscaler_launch_agents"
fi
if [[ -n "$zscaler_user_agents" && -n "$userID" ]]; then
    echo "Unloading user Zscaler launch agents..."
    while IFS= read -r f; do launchctl bootout gui/"$userID" "$f" 2>/dev/null || true; done <<< "$zscaler_user_agents"
fi
if [[ -n "$zscaler_daemons" ]]; then
    echo "Unloading Zscaler launch daemons..."
    while IFS= read -r f; do launchctl bootout system "$f" 2>/dev/null || true; done <<< "$zscaler_daemons"
fi

# Kill all Zscaler processes (may be running under multiple users)
echo "Stopping all Zscaler processes..."
pkill -f "Zscaler" 2>/dev/null || true
sleep 2
pkill -9 -f "Zscaler" 2>/dev/null || true
sleep 1

# Remove launch files
echo "Removing Zscaler launch agents and daemons..."
for list in "$zscaler_launch_agents" "$zscaler_user_agents" "$zscaler_daemons"; do
    [[ -n "$list" ]] || continue
    while IFS= read -r f; do rm -f "$f"; done <<< "$list"
done

# Forget package receipts one by one (pkgutil --forget does not take wildcards)
if [[ -n "$zscaler_packages" ]]; then
    echo "Forgetting Zscaler package receipts..."
    while IFS= read -r p; do pkgutil --forget "$p" >/dev/null 2>&1 || true; done <<< "$zscaler_packages"
fi

# Remove the whole Zscaler folder
echo "Removing Zscaler application directory..."
rm -rf "/Applications/Zscaler" 2>/dev/null || true

# Support files (UPM service controller and data)
echo "Removing Zscaler support files..."
rm -rf "/Library/Application Support/Zscaler" 2>/dev/null || true

echo "Cleanup completed."
