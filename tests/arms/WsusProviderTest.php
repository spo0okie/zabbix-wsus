<?php

use app\components\integrations\IntegrationsRegistry;
use app\components\integrations\PanelsWidget;
use app\models\Comps;
use wsuslive\arms\WsusProvider;

/** Подмена только HTTP-транспорта, включая ошибки и перенаправления. */
class TestWsusProvider extends WsusProvider
{
    public array $responses = [];
    public array $urls = [];

    /** Выдаёт очередной ответ сервиса. */
    protected function request(string $url): array
    {
        $this->urls[] = $url;
        if (!$this->responses) throw new RuntimeException('timeout');
        return array_shift($this->responses);
    }
}

/** Проверяет провайдер и его взаимодействие с виджетом ARMS. */
final class WsusProviderTest extends PHPUnit\Framework\TestCase
{
    private Comps $pc;
    private TestWsusProvider $provider;
    private const REPORT = ['host'=>'pc.example.org', 'lastReportedUtc'=>'2026-12-21T11:40:00Z',
        'pending'=>1, 'failed'=>0, 'unknown'=>1, 'reboot'=>0];
    private const URL = 'http://branch.example.org:8530/wsus-live/updates.ashx?host=pc.example.org';

    /** Изолируем модель от БД и регистрируем провайдер обычным способом. */
    protected function setUp(): void
    {
        $this->pc = new class extends Comps {
            /** Минимальные атрибуты для проверки без БД. */
            public function attributes() { return ['id', 'os', 'name', 'sandbox_id']; }
            /** Обход загрузки домена из БД. */
            public function getFqdn() { return $this->name; }
            /** Тест не требует событий сохранения. */
            public function behaviors() { return []; }
        };
        $this->pc->setAttribute('name', 'pc.example.org');
        $this->pc->setAttribute('id', 42);
        $this->pc->setAttribute('os', 'Windows 11');
        $this->pc->setIsNewRecord(false);
        Yii::$app->params['integrations'] = ['wsus'=>['class'=>TestWsusProvider::class, 'url'=>'http://head.example.org:8530']];
        Yii::$app->params['authorizedView'] = false;
        IntegrationsRegistry::reset();
        $this->provider = IntegrationsRegistry::provider('wsus');
    }

    /** Проверяет реальные фильтры виджета и отсутствие запросов при открытии. */
    public function testWidget(): void
    {
        $widget = fn() => PanelsWidget::widget(['model'=>$this->pc]);
        $this->assertStringContainsString('WSUS', $widget());
        $this->assertSame([], $this->provider->urls);
        Yii::$app->params['authorizedView'] = true;
        $this->assertSame('', $widget());
        Yii::$app->params['authorizedView'] = false;
        $this->pc->setAttribute('sandbox_id', 1);
        $this->assertNull($this->provider->binding($this->pc));
        $this->pc->setAttribute('os', 'Linux');
        $this->assertSame('', $widget());
    }

    /** Сводка и новая версия отчёта, включая сброс счётчика и экранирование. */
    public function testReport(): void
    {
        $report = array_replace(self::REPORT, ['pending'=>2, 'failed'=>1, 'reboot'=>1, 'updates'=>[
            ['id'=>'a','title'=>'<script>x</script>', 'kb'=>['KB12'], 'state'=>'Downloaded'],
            ['id'=>'b','title'=>'Ошибка KB', 'kb'=>[], 'state'=>'Failed'],
            ['id'=>'c','title'=>'', 'kb'=>[], 'state'=>'InstalledPendingReboot'],
        ]]);
        $this->provider->responses = [[302,'',self::URL], [200,json_encode(self::REPORT),null],
            [302,'',self::URL.'&details=1'], [200,json_encode($report),null],
            [200,json_encode(array_replace(self::REPORT, ['pending'=>0,'updates'=>[]])),null]];
        $summary = $this->provider->renderPanel('summary', $this->pc);
        $this->assertStringContainsString('21.12.2026 14:40', $summary);
        $this->assertStringContainsString('Нет сведений', $summary);
        $this->assertSame(self::URL, $this->provider->urls[1]);
        $details = $this->provider->renderPanel('details', $this->pc);
        $this->assertStringContainsString('&lt;script&gt;', $details);
        $this->assertLessThan(strpos($details, 'KB12'), strpos($details, 'Ошибка KB'));
        $this->assertStringContainsString('Ждут перезагрузки', $details);
        $this->assertFalse($this->provider->cacheable);
        $empty = $this->provider->renderPanel('details', $this->pc);
        $this->assertStringNotContainsString('<button', $empty);
        // Для локального браузерного теста экспортируем только синтетические данные.
        if ($dir = getenv('WSUS_TEST_HTML')) {
            foreach (compact('summary','details','empty') as $name => $html) file_put_contents("$dir/$name.html", $html);
        }
    }

    /** Проверяет ошибки транспорта, контракта и границы перехода. */
    public function testErrors(): void
    {
        foreach (['branch.example.org.evil','evil.org','user@branch.example.org','head.example.org'] as $name) {
            $this->provider->responses[] = [302,'',str_replace('branch.example.org',$name,self::URL)];
            $this->assertStringContainsString('Недопустимый', $this->provider->renderPanel('summary',$this->pc));
        }
        // Запрещены подмена порта, запроса и пути обработчика.
        foreach (['8530'=>'8531','host=pc'=>'host=other','updates.ashx'=>'status.ashx'] as $from=>$to) {
            $this->provider->responses[] = [302,'',str_replace((string)$from,$to,self::URL)];
            $this->assertStringContainsString('Недопустимый', $this->provider->renderPanel('summary',$this->pc));
        }
        $this->provider->responses = [[302,'',self::URL], [302,'',self::URL], [200,'<html>',null],
            [503,'{"error":"no_report"}',null], [200,json_encode(self::REPORT),null]];
        foreach (['Повторное','недоступен','Ещё нет','Некорректный','недоступен'] as $message) {
            $panel = $message === 'Некорректный' ? 'details' : 'summary';
            $this->assertStringContainsString($message, $this->provider->renderPanel($panel,$this->pc));
            $this->assertFalse($this->provider->cacheable);
        }
    }
}
