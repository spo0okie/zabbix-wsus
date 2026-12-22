<?php
use yii\helpers\Html;
use yii\helpers\Url;
use wsuslive\arms\WsusProvider;

/** @var WsusProvider $provider */
/** @var app\models\Comps $model */
/** @var array $data */
/** @var bool $details */
/** @var bool $compact */

// В браузер передаём только внутренний URL с идентификатором карточки.
$url = Url::to(['/integrations/panel', 'provider' => $provider->id, 'panel' => 'details',
    'class' => 'comps', 'id' => $model->id, 'refresh' => 1, 'compact' => (int)$compact]);
?>
<div class="wsus-report" data-url="<?= Html::encode($url) ?>">
    <?php foreach (['pending' => 'Ожидают установки', 'reboot' => 'Ждут перезагрузки'] as $group => $label): ?>
        <?php if ($group === 'reboot' && !$data[$group]) continue; ?>
        <span class="me-2"><?= $label ?>
            <?= $data[$group] ? Html::button((string)$data[$group], [
                'class' => 'btn btn-link p-0 align-baseline fw-bold',
                'data-group' => $group, 'aria-expanded' => 'false',
                'aria-label' => $label.' '.$data[$group],
            ]) : '0' ?>
            <?php if ($group === 'pending' && $data['failed']): ?>
                <span class="text-danger">(с ошибкой <?= $data['failed'] ?>)</span>
            <?php endif ?>
        </span>
    <?php endforeach ?>
    <?php if ($data['unknown']): ?>
        <span class="text-warning">Нет сведений по <?= $data['unknown'] ?> обновл.</span>
    <?php endif ?>
    <div class="small text-secondary">Последний отчёт компьютера
        <?= Html::encode(Yii::$app->formatter->asDatetime($data['lastReportedUtc'], 'php:d.m.Y H:i')) ?>
    </div>
    <div role="status" class="small text-secondary"></div>
    <?php if ($details): ?>
        <div class="table-responsive mt-2" hidden>
            <table class="table table-sm">
                <thead><tr><th>KB</th><th>Обновление</th><th>Статус</th></tr></thead>
                <tbody>
                <?php foreach ($data['updates'] as $row): ?>
                    <tr data-state="<?= $row['state'] === 'InstalledPendingReboot' ? 'reboot' : 'pending' ?>">
                        <td><?= Html::encode(implode(', ', $row['kb']) ?: '—') ?></td>
                        <td class="text-break"><?= Html::encode($row['title'] ?: $row['id']) ?></td>
                        <td class="<?= $row['state'] === 'Failed' ? 'text-danger' : '' ?>">
                            <?= WsusProvider::STATES[$row['state']] ?>
                        </td>
                    </tr>
                <?php endforeach ?>
                </tbody>
            </table>
        </div>
    <?php endif ?>
</div>
<?php if (!$details): ?>
<script>
(function ($) {
    // Одна подписка для основной и компактных карточек, включая обновления через AJAX.
    const selector = '.wsus-report button[data-group]';
    $(document).off('click.wsus', selector).on('click.wsus', selector, function () {
        const panel = this.closest('.wsus-report');
        const group = this.dataset.group;
        const status = panel.querySelector('[role=status]');
        if (panel.querySelector('table')) {
            show(panel, group, this.getAttribute('aria-expanded') !== 'true');
            return;
        }

        // При ошибке сохраняем сводку и разрешаем повторить запрос.
        const buttons = $(panel).find('button').prop('disabled', true);
        status.textContent = 'Загрузка обновлений…';
        $.ajax({url: panel.dataset.url, dataType: 'html', timeout: 30000})
            .done(function (html) {
                if (!panel.isConnected) return;
                const nodes = $($.parseHTML(html));
                const next = nodes.filter('.wsus-report')[0];
                if (!next || !next.querySelector('table')) {
                    status.textContent = nodes.filter('.wsus-error').text() || 'Не удалось получить список обновлений';
                    return;
                }
                // Заменяем счётчики и строки одновременно, даже если отчёт изменился.
                panel.replaceWith(next);
                show(next, group, true);
            })
            .fail(function () { status.textContent = 'Не удалось получить список обновлений'; })
            .always(function () { buttons.prop('disabled', false); });
    });

    // Обе группы получены одним запросом, переключение выполняется локально.
    function show(panel, group, open) {
        const status = panel.querySelector('[role=status]');
        const rows = panel.querySelectorAll('tr[data-state]');
        let count = 0;
        rows.forEach(function (row) {
            row.hidden = row.dataset.state !== group;
            if (!row.hidden) count++;
        });
        panel.querySelector('.table-responsive').hidden = !open || !count;
        panel.querySelectorAll('button').forEach(function (button) {
            button.setAttribute('aria-expanded', String(open && button.dataset.group === group));
        });
        status.textContent = count ? '' : 'Список уже пуст';
    }
})(jQuery);
</script>
<?php endif ?>
