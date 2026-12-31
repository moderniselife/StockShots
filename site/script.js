{
  const strips = {
    a: [['font-grid', 'Font Book'], ['chess', 'Chess'], ['tips-1', 'Tips'], ['grapher-3d', 'Grapher'], ['calculator', 'Calculator'], ['font-samples', 'Font Book']],
    b: [['grapher-2d', 'Grapher'], ['font-list', 'Font Book'], ['color-meter', 'Digital Color Meter'], ['tips-2', 'Tips'], ['dictionary', 'Dictionary'], ['colorsync', 'ColorSync Utility']],
  };
  let frame = 1;
  for (const [name, shots] of Object.entries(strips)) {
    const cells = shots.map(([file, app]) =>
      `<div class="cell"><span>${app}<b>${frame++}A</b></span><img src="img/${file}.jpg" alt=""></div>`).join('');
    // Twice, so the loop has no seam.
    document.querySelector('.strip.' + name).innerHTML = cells + cells;
  }

  const unticked = [
    ['Apps', 'takes over the screen'], ['FaceTime', 'turns on the camera'], ['iPhone Mirroring', 'connects to your iPhone'],
    ['Messages', 'sends read receipts'], ['Migration Assistant', 'closes every other app'], ['Mission Control', 'takes over the screen'],
    ['Passwords', 'shows saved logins'], ['Phone', 'can place calls'], ['Photo Booth', 'turns on the camera'],
    ['Screen Sharing', 'asks for a connection'], ['Screenshot', 'shows its overlay'], ['Siri', 'starts listening'],
    ['Time Machine', 'takes over the screen'], ['VoiceOver Utility', 'can start VoiceOver'], ['Boot Camp Assistant', 'can change partitions'],
  ];
  document.getElementById('tags').innerHTML = unticked.map(([app, why]) => `<li><b>${app}</b><span>${why}</span></li>`).join('');

  const button = document.getElementById('copy');
  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(document.getElementById('cmd').textContent);
      button.textContent = 'Copied';
    } catch {
      button.textContent = 'Press ⌘C';
      getSelection().selectAllChildren(document.getElementById('cmd'));
    }
    setTimeout(() => { button.textContent = 'Copy'; }, 2000);
  });
}
