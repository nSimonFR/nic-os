import os
import runpy


class Plugin:
    async def _main(self):
        # Before the menu selects one of them, and again at each start: Steam may clean its folder.
        runpy.run_path(
            os.path.join(os.path.dirname(os.path.realpath(__file__)), "layouts.py")
        )
