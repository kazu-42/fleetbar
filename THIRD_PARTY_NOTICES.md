# Third-party notices

FleetBar uses the following third-party software.

## MachineStatus (Rayon)

FleetBar reads the CPU, load, memory, disk, network and process figures of
the servers it monitors over SSH with the `MachineStatus` Swift package from
Rayon. It is used as a package dependency, unmodified, from the git
submodule `Vendor/Rayon`.

- Project: Rayon, https://github.com/mizorewww/Rayon
- Package: `Foundation/MachineStatus`
- Pinned commit: `06407f337355be1ec2cb7d56eed9092051608986`
- License: MIT

```
MIT License

Copyright (c) 2022 Lakr Aream
Copyright (c) 2026 mizorewww and Rayon contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
