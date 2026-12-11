#!/usr/bin/env python3
# PROJECT: taskwarrior-sync
"""
Hook to ensure 'fresh' and 'review' tags are mutually exclusive.
If 'review', 'claude', or 'codex' tag is added, remove 'fresh' tag.
If 'fresh' tag is added, remove 'review' tag.
"""

import sys
import json

def main():
    try:
        # Read the 'before' and 'after' task JSON from stdin
        before_json = sys.stdin.readline()
        after_json = sys.stdin.readline()

        # Parse JSON data
        before = json.loads(before_json)
        after = json.loads(after_json)

        # Get tags from before and after
        before_tags = set(before.get('tags', []))
        after_tags = set(after.get('tags', []))
        
        # Check if a review or agent runner tag was added.
        if any(
            tag not in before_tags and tag in after_tags
            for tag in ("review", "claude", "codex")
        ):
            # Remove 'fresh' tag if it exists
            if 'fresh' in after_tags:
                after_tags.remove('fresh')
                after['tags'] = list(after_tags)
        
        # Check if 'fresh' tag was added
        elif 'fresh' not in before_tags and 'fresh' in after_tags:
            # Remove 'review' tag if it exists
            if 'review' in after_tags:
                after_tags.remove('review')
                after['tags'] = list(after_tags)
        
        # Output the modified 'after' task JSON
        print(json.dumps(after))

    except Exception as e:
        print(f"Error: {str(e)}", file=sys.stderr)
        sys.exit(1)

if __name__ == '__main__':
    main()
