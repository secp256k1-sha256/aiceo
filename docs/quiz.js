(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const amazon = 'https://www.aboutamazon.com/news/company-news/';
  const berkshire = 'https://www.berkshirehathaway.com/letters/';
  // Keep IDs stable so a shared link always deals the same hand.
  const cards = {
    a: ['It is not necessary for any one department to know what any other department is doing.',
      'Henry Ford, My Life and Work', 'https://www.gutenberg.org/cache/epub/7213/pg7213-images.html',
      'The original microservices architecture.'],
    b: ['The process is not the thing.', 'Jeff Bezos, 2016', amazon + '2016-letter-to-shareholders',
      'Please update the process to reflect this.'],
    c: ['Because everyone has a great deal to do, a very great deal gets done.',
      'Warren Buffett, 1979', berkshire + '1979.html', 'The board has approved more work.'],
    d: ['One thing I love about customers is that they are divinely discontent.',
      'Jeff Bezos, 2017', amazon + '2017-letter-to-shareholders', 'Support has opened a ticket with heaven.'],
    e: ['Overall, however, we\'ve done better by avoiding dragons than by slaying them.',
      'Warren Buffett, 1989', berkshire + '1989.html', 'The dragon has been moved to the backlog.'],
    f: ['We will work hard to spend wisely and maintain our lean culture.',
      'Jeff Bezos, 1997', amazon + 'amazons-original-1997-letter-to-shareholders', 'Please bring your own chair.'],
    g: ['We should be able to tell whether a meeting worked by the meetings it prevented.'],
    h: ['I want fewer people in the room and more people who feel they were in the room.'],
    i: ['There is little value in arriving on time at a decision we have already made.'],
    j: ['Our best people know which rules to ignore. We should probably ask them.'],
    k: ['Every escalation is a small vote of confidence in the layer above you.'],
    l: ['The first sign of a healthy culture is that bad news travels faster than the person who caused it.'],
    m: ['If the work is still on schedule, what exactly are we doing to get ahead of it?'],
    n: ['We have made it considerably easier to find out why nothing has happened.']
  };
  const count = 10;
  const buttons = [$('human'), $('ai')];
  let deck, score, index, answered;

  const isHuman = id => cards[id].length > 1;

  function shuffle(ids) {
    for (let i = ids.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      [ids[i], ids[j]] = [ids[j], ids[i]];
    }
    return ids;
  }

  // A fair hand has 4 to 6 human quotes, so one repeated answer never beats a coin.
  function fair(ids) {
    const humans = ids.filter(isHuman).length;
    return humans >= 4 && humans <= count - 4;
  }

  function deal() {
    const ids = shuffle(Object.keys(cards));
    const humans = 4 + Math.floor(Math.random() * 3);
    return shuffle([...ids.filter(isHuman).slice(0, humans),
      ...ids.filter(id => !isHuman(id)).slice(0, count - humans)]);
  }

  function start(ids) {
    deck = ids;
    score = index = 0;
    $('notice').textContent = '';
    $('result').hidden = true;
    $('question').hidden = false;
    $('track').replaceChildren(...deck.map(() => document.createElement('span')));
    show();
    $('quiz').hidden = false;
  }

  function show() {
    answered = false;
    $('round').textContent = 'Quote ' + (index + 1) + ' / ' + count;
    $('points').textContent = score + ' correct';
    $('track').children[index].className = 'current';
    $('quote').textContent = '“' + cards[deck[index]][0] + '”';
    $('feedback').replaceChildren();
    $('next').hidden = true;
    for (const button of buttons) {
      button.disabled = false;
      button.className = '';
      button.setAttribute('aria-describedby', 'quote');
    }
  }

  function guess(choice) {
    if (answered) return;
    answered = true;
    const [, author, url, joke] = cards[deck[index]];
    const correct = author ? 0 : 1;
    const hit = choice === correct;
    if (hit) score++;
    $('points').textContent = score + ' correct';
    $('track').children[index].className = hit ? 'hit' : 'miss';
    for (const button of buttons) button.disabled = true;
    buttons[correct].className = 'hit';
    if (!hit) buttons[choice].className = 'miss';
    const feedback = $('feedback');
    feedback.textContent = hit ? 'Correct! ' : 'Missed it. ';
    if (author) {
      const link = document.createElement('a');
      link.href = url;
      link.textContent = author;
      link.target = '_blank';
      link.rel = 'noopener noreferrer';
      feedback.append('Human manager · ', link, document.createElement('br'), joke);
    } else {
      feedback.append('AiCeo · AI-written for this quiz.');
    }
    $('next').textContent = index === count - 1 ? 'See my review →' : 'Next quote →';
    $('next').hidden = false;
    $('next').focus({preventScroll: true});
  }

  function finish() {
    $('question').hidden = true;
    $('result').hidden = false;
    $('round').textContent = 'Review complete';
    $('verdict').textContent = score + '/' + count + ' · ' + (score === count ? 'Cron whisperer' :
      score >= 7 ? 'Executive detector' : score >= 4 ? 'Statistically management' : 'Board material');
    $('review').textContent = score === count ? 'You can spot a cron job. It can still schedule a one-on-one.' :
      score >= 7 ? 'You spotted management. Management has spotted you. Quick call?' :
      score >= 4 ? 'You could have flipped a coin. We’ve promoted the coin.' :
      'You have a remarkable degree of trust in artificial leadership.';
    $('verdict').focus({preventScroll: true});
  }

  function challenge() {
    return 'I scored ' + $('verdict').textContent + ' on the Management Turing Test. ' +
      $('review').textContent + ' Can you beat me? https://anyupdates.dev/?round=' + deck.join('') + '#test';
  }

  function save() {
    const canvas = document.createElement('canvas');
    canvas.width = 1200;
    canvas.height = 630;
    const ctx = canvas.getContext('2d');
    ctx.fillStyle = '#101713';
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    function line(value, size, y, color = '#e4ebe6') {
      ctx.fillStyle = color;
      ctx.font = 'bold ' + size + 'px system-ui, sans-serif';
      ctx.fillText(value, 72, y, 1056);
    }
    line('AiCeo   /   PERFORMANCE REVIEW', 26, 85, '#a6e3a1');
    line('Management Turing Test', 60, 185);
    line($('verdict').textContent, 68, 294, '#a6e3a1');
    [...$('track').children].forEach((bar, i) => {
      ctx.fillStyle = getComputedStyle(bar).backgroundColor;
      ctx.fillRect(72 + i * 106, 345, 96, 14);
    });
    const review = $('review').textContent;
    const split = review.lastIndexOf(' ', 42);
    line(review.slice(0, split), 38, 440);
    line(review.slice(split + 1), 38, 488);
    line('Human manager or cron job?    anyupdates.dev/#test', 30, 577, '#a6e3a1');
    const link = document.createElement('a');
    link.download = 'aiceo-review-' + score + '.png';
    link.href = canvas.toDataURL();
    link.click();
  }

  buttons.forEach((button, i) => button.onclick = () => guess(i));
  $('next').onclick = () => {
    if (++index === count) return finish();
    show();
    buttons[0].focus({preventScroll: true});
  };
  $('again').onclick = () => {
    start(deal());
    buttons[0].focus({preventScroll: true});
  };
  $('copy').onclick = async () => {
    const message = challenge();
    try {
      await navigator.clipboard.writeText(message);
      $('notice').textContent = 'Copied! Your colleagues get the same ten quotes.';
    } catch {
      $('notice').textContent = message;
    }
  };
  $('save').onclick = save;
  const ids = [...(new URLSearchParams(location.search).get('round') || '')];
  start(ids.length === count && new Set(ids).size === count && ids.every(id => Object.hasOwn(cards, id)) &&
    fair(ids) ? ids : deal());
})();
